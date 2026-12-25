"""Check the gallery contract and SC2-to-video timing for match highlights."""

import hashlib
import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from film_highlights import highlights


class FilmHighlightsTests(unittest.TestCase):
    def setUp(self):
        self.temp = TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.runtime = Path(self.temp.name)
        self.replay = self.runtime / "001_Mothman-X_vs_Kosec.SC2Replay"
        payload = b"local replay"
        self.replay.write_bytes(payload)
        self.sha = hashlib.sha256(payload).hexdigest()
        self.metadata = {
            "title": "Mothman-X vs Kosec",
            "replay_path": str(self.replay),
            "key": self.sha,
            "start_loop": 400,
            "stop": 600,
            "result": "Loss",
            "caption": "The Reapers crossed into the natural.",
            "match_id": 5232149,
        }
        players = [
            {"m_name": b"Mothman-X", "m_race": b"Zerg", "m_result": 2},
            {"m_name": b"Kosec", "m_race": b"Terran", "m_result": 1},
        ]
        details = patch(
            "film_highlights._replay_details",
            return_value=(
                self.sha,
                1800,
                "Ultralove AIE",
                1798218000,
                players,
            ),
        )
        self.addCleanup(details.stop)
        self.details = details.start()
        timing = patch("film_highlights._video_frames", return_value=(108, 11))
        self.addCleanup(timing.stop)
        self.timing = timing.start()

    def clip(self, where, stem, **metadata):
        directory = self.runtime / where
        directory.mkdir(parents=True, exist_ok=True)
        (directory / f"{stem}.game.mp4").write_bytes(b"video")
        (directory / f"{stem}.game.jpg").write_bytes(b"poster")
        (directory / f"{stem}.json").write_text(json.dumps(self.metadata | metadata))

    def test_returns_full_gallery_schema_and_excludes_held_frames(self):
        self.clip("highlights", self.sha)
        (row,) = highlights(self.runtime)
        self.assertRegex(row["key"], r"^[0-9a-f]{24}$")
        self.assertEqual(row["collection"], "Ladder")
        self.assertEqual(row["player_slot"], 1)
        self.assertEqual(
            (row["race"], row["enemy"], row["result"]), ("Zerg", "Terran", "Loss")
        )
        self.assertEqual((row["start"], row["end"]), (400, 598))
        self.assertEqual(
            (row["video_fps"], row["video_step"], row["video_frames"]), (11, 2, 100)
        )
        self.assertEqual(row["recorded"], 1798218000)
        self.assertEqual(row["match_id"], 5232149)
        self.assertEqual(row["sha"], self.sha)
        self.assertTrue(Path(row["video"]).is_absolute())
        self.assertTrue(Path(row["poster"]).is_absolute())
        self.assertEqual(row["p1"], {})
        self.assertEqual(row["p2"], {})
        self.assertEqual(row["fronts"], [])

    def test_distinct_cuts_survive_and_featured_wins_duplicate(self):
        self.clip("highlights", self.sha)
        self.clip("drill-gallery/featured", "5232149", caption="Featured cut")
        self.clip(
            "highlights", "next-cut", start_loop=500, stop=700, recorded=1798218111
        )
        newer, older = highlights(self.runtime)
        self.assertEqual(newer["start"], 500)
        self.assertEqual(older["description"], "vs Kosec: Featured cut")
        self.assertNotEqual(newer["key"], older["key"])

    def test_title_can_select_the_second_replay_player(self):
        sha, end, title, recorded, players = self.details.return_value
        self.details.return_value = (sha, end, title, recorded, players[::-1])
        self.clip("drill-gallery/featured", "5232149")
        (row,) = highlights(self.runtime)
        self.assertEqual(row["player_slot"], 2)
        self.assertEqual(
            (row["race"], row["enemy"], row["result"]), ("Zerg", "Terran", "Loss")
        )

    def test_rejects_stale_hash_disputed_result_or_mismatched_timing(self):
        self.clip("highlights", "hash", key="f" * 64)
        self.clip("highlights", "result", result="Win")
        self.clip("highlights", "clock", stop=610)
        self.assertEqual(highlights(self.runtime), [])

    def test_rejects_missing_poster_or_unplayable_video(self):
        self.clip("highlights", self.sha)
        self.timing.return_value = None
        self.assertEqual(highlights(self.runtime), [])
        self.timing.return_value = (108, 11)
        (self.runtime / "highlights" / f"{self.sha}.game.jpg").unlink()
        self.assertEqual(highlights(self.runtime), [])
