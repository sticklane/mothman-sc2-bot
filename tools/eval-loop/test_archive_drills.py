import tempfile
import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import patch

from archive_drills import player_view, pro_fields, tracker_sites
from pair_drills import write_drills


class ArchiveDrillsTests(unittest.TestCase):
    def setUp(self):
        self.peer = {
            "key": "proa",
            "loop": 240,
            "side": 1,
            "tags": [3, 4],
            "kind": "kill",
            "event": 300,
            "patch": "5",
            "overlap": 2 / 3,
        }
        self.site = {
            "loop": 240,
            "bases": [],
            "xy": [1, 1],
            "patch": "5",
            "map": "A",
            "players": ["A", "B"],
            "upgrades": [[], []],
            "armies": [{"marine": 1}, {"zealot": 1}],
            "interaction": {
                "loop": 300,
                "kind": "kill",
                "side": 1,
                "tags": [3, 4],
                "source": "Marine",
                "target": "Zealot",
            },
        }
        self.local = dict(self.site, peers={"recent": {"direct": self.peer}})
        self.attack = {
            "loop": 160,
            "tags": [5, 6],
            "pair": ["marine", "zealot"],
            "role": "field",
            "peers": self.local["peers"],
        }

    def test_two_streams_keep_one_pro_pair_and_preserve_detection_counts(self):
        counts, best = Counter(), {}
        sites = [
            self.local,
            dict(self.local, bases=[1]),
            dict(self.local, interaction=dict(self.local["interaction"], kind="near")),
            dict(self.local, peers={"recent": {"movement": self.peer}}),
        ]
        tracker_sites({"sha": "local", "sites": sites}, best, counts)
        self.assertEqual(
            (counts["pairs"], counts["either_direct"], counts["field_direct"]),
            (3, 2, 1),
        )
        visible = Counter()
        player_view(
            {
                "job": {"mid": "seen-1"},
                "counts": {"truncated": 1},
                "kills": [{"tracker": False, "same_tick": False, "last_seen": 0}],
                "attacks": [self.attack],
            },
            best,
            visible,
        )
        self.assertEqual(
            (visible["tracker"], visible["same_tick"], visible["seen_before"]),
            (0, 0, 1),
        )
        with patch(
            "archive_drills.read", return_value={"year": 2026, "sites": [self.site]}
        ):
            ((peer, local),) = pro_fields(Path("."), [("a", "recent")], best)
        self.assertEqual(
            (peer["tags"], local["tags"], local["evidence"]), ([3, 4], [5, 6], "vision")
        )

    def test_stale_full_tags_do_not_join(self):
        best = {}
        tracker_sites({"sha": "local", "sites": [self.local]}, best, Counter())
        replaced = dict(
            self.site, interaction=dict(self.site["interaction"], tags=[3, 5])
        )
        with (
            patch("archive_drills.read", return_value={"sites": [replaced]}),
            self.assertRaisesRegex(ValueError, "absent"),
        ):
            list(pro_fields(Path("."), [("a", "recent")], best))

    def test_disjoint_fields_on_same_frame_survive(self):
        def fields():
            for i in (0, 1, 32):
                yield (
                    dict(self.site | self.peer, xy=[i, 0], tags=[3 + i, 4 + i]),
                    self.attack,
                )

        with (
            tempfile.TemporaryDirectory() as tmp,
            patch("pair_drills.arena_module") as arena,
            patch("pair_drills.load"),
            patch("pair_drills.position_samples", return_value={240: {}}),
            patch("pair_drills.field_units", return_value={"our_race": "terran"}),
        ):
            arena.return_value.validate_scenarios.return_value = []
            self.assertEqual(
                len(write_drills(Path(tmp), Path(tmp), fields(), parallel=True)), 2
            )
            self.assertEqual(len(write_drills(Path(tmp), Path(tmp), fields())), 1)
