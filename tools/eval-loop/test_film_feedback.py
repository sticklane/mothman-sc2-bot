import json
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from unittest.mock import patch

import drill_gallery
import film_feedback as feedback
import pair
from drill_worker import digest
from film_media import span


class ReviewTests(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.home = Path(d.name)
        self.root = self.home / "runtime/drill-gallery"
        self.root.mkdir(parents=True)
        self.row = {
            "key": "abc",
            "name": "blink",
            "race": "Protoss",
            "enemy": "Zerg",
            "fronts": [{"xy": [4, 6]}, {"xy": [20, 40]}],
            "start": 4,
            "end": 81,
            "sha": "example",
            "rev": "old",
        }
        self.catalog = {
            k: {
                "id": k,
                "our_race": "Protoss",
                "enemy_race": "Zerg",
                "description": k,
                "category": "tactics",
                "p1_units": [[k, 1, 0, 0]],
            }
            for k in ["blink", "oracle", "phoenix"]
        }
        self.request = {
            "clip": "abc",
            "loop": 48,
            "text": "Pull the wounded unit back",
            "front": 2,
        }

    def note(self, **kw):
        drill_gallery.add_note(
            self.root, {"abc": self.row}, self.request | kw, self.catalog
        )

    def test_front_and_origin_survive_reopen(self):
        self.note()
        (n,) = feedback.pending(self.root)
        self.assertEqual(n["scenario"], "blink")
        self.assertEqual(n["context"]["location"], [20, 40])
        self.assertEqual(n["context"]["sha"], "example")
        self.assertEqual(n["loop"], 48)
        for bad in [
            {"front": 0},
            {"front": True},
            {"front": 3},
            {"scenario": "../foo"},
        ]:
            with self.assertRaises(ValueError):
                self.note(**bad)
        self.assertEqual([n], feedback.pending(self.root))

    def test_related_drills_only_with_named_units_and_same_matchup(self):
        self.row.update(name="Game", collection="Ladder")
        self.note(text="Keep the Oracle on the workers")
        self.note(text="Get out earlier")
        self.row["enemy"] = "Terran"
        self.note(text="Keep the Oracle on the workers")
        self.note(scenario="phoenix")
        self.assertEqual(
            [n["scenario"] for n in feedback.pending(self.root)],
            ["phoenix", None, None, "oracle"],
        )
        self.row["enemy"] = "Zerg"
        self.assertEqual(
            feedback.route(self.row, "Oracle or Phoenix", self.catalog),
            (None, "review"),
        )

    def test_freezes_a_complete_shard_and_reconnects_the_result(self):
        self.note()
        self.note()
        self.note(scenario="")
        self.fixture()
        with (
            patch.object(pair, "HOME", self.home),
            patch.object(pair, "ARENA", self.home),
        ):
            path = pair.reviewed_shard(self.home, self.home, self.home, 0)
            frozen = json.loads(path.read_bytes())
            self.assertEqual(frozen["scenario_ids"], ["oracle", "blink"])
            self.assertEqual(len(frozen["review_notes"]), 2)
            self.assertEqual(frozen["review_notes"][0]["body"], self.request["text"])
            with closing(drill_gallery.connect(self.root)) as db, db:
                feedback.update(db, 1, "Withdrawn")
            self.assertEqual(
                pair.reviewed_shard(self.home, self.home, self.home, 0), path
            )
            self.assertEqual(json.loads(path.read_bytes()), frozen)
            result = {
                "id": "blink",
                "result": "win",
                "baseline_result": "loss",
                "delta": 1,
            }
            feedback.report(self.root, frozen["review_notes"], [result], "trial")
            notes = drill_gallery.notes(self.root)
            self.assertEqual(notes[1]["report"]["job"], "trial")
            self.assertIsNone(notes[2]["report"])
            self.assertIsNone(
                pair.reviewed_shard(self.home, self.home, self.home / "next", 1)
            )
            with closing(drill_gallery.connect(self.root)) as db, db:
                feedback.update(db, 1, None)
            self.assertEqual(len(feedback.pending(self.root)), 3)

    def fixture(self):
        tools = self.home / "tools"
        tools.mkdir()
        (tools / "sc2-tactics-arena.py").touch()
        data = json.dumps({"scenarios": list(self.catalog.values())}).encode()
        (tools / "arena-scenarios.json").write_bytes(data)
        (self.home / "maps").mkdir()
        (self.home / "maps/AcropolisAIE.SC2Map").touch()
        pair.save(
            self.home / "shards.json",
            {
                "catalog_sha256": digest(data),
                "shards": [["oracle"], ["phoenix", "blink"]],
            },
        )

    def test_revisions_include_reviewed_drills_without_duplicates(self):
        self.note()
        self.fixture()
        (self.home / "ready").touch()
        pair.save(
            self.home / "details.json",
            {"catalog": pair.digest(list(self.catalog.values()))},
        )
        pair.save(self.home / "drills.json", {"scenario_ids": ["blink"]})
        with patch.object(pair, "HOME", self.home):
            data = json.loads(
                pair.target_ids(self.home, self.home, self.home).read_bytes()
            )
        self.assertEqual(data["scenario_ids"], ["blink"])
        self.assertEqual(data["review_notes"][0]["id"], 1)

    def test_video_ranges(self):
        for header, expected in [
            (None, (0, 9)),
            ("bytes=2-", (2, 9)),
            ("bytes=-3", (7, 9)),
            ("bytes=0-0", (0, 0)),
            ("bytes=3-20", (3, 9)),
        ]:
            self.assertEqual(span(header, 10), expected)
        for bad in ["bytes=10-", "bytes=-", "bytes=5-2", "bytes=-0", "bytes=0-1,3-5"]:
            with self.assertRaises(ValueError):
                span(bad, 10)
