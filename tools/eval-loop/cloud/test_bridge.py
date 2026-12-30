"""Exercise the cloud/local boundary without cloud credentials."""

import copy
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import bridge
import drill_gallery
import film_feedback
from objects import Conflict


class BridgeTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.db = drill_gallery.connect(self.root)
        self.addCleanup(self.db.close)
        with self.db:
            self.db.execute("INSERT INTO notes(id,body) VALUES(1,'private')")
        self.note = {
            "id": 1,
            "version": 1,
            "request_id": "a" * 36,
            "name": "a drill",
            "clip": "demo",
            "loop": 24,
            "created": 1,
            "body": "pull back",
            "context": {"front": 2},
            "scenario": "drill",
            "basis": "chosen",
            "resolution": None,
            "report": None,
        }

    def test_duplicate_delivery_and_separate_local_ids(self):
        with self.db:
            for _ in range(2):
                self.assertFalse(bridge.merge(self.db, [self.note]))
            self.assertEqual(
                [r[0] for r in self.db.execute("SELECT body FROM notes ORDER BY id")],
                ["private", "pull back"],
            )
            film_feedback.update(self.db, 2, "checked")
            self.assertTrue(bridge.merge(self.db, [self.note]))
            self.assertEqual(self.note["resolution"], "checked")
            self.assertNotIn("private", str(self.note))
            self.assertFalse(bridge.merge(self.db, [self.note]))
            with self.assertRaises(ValueError):
                bridge.merge(self.db, [dict(self.note, request_id="b" * 36)])

    def test_withdrawal_wins_over_delayed_result(self):
        with self.db:
            bridge.merge(self.db, [self.note])
            self.db.execute("""INSERT INTO results VALUES(2,'{"job":"trial"}')""")
        withdrawn = dict(self.note, resolution="Withdrawn", version=2)
        with (
            patch.object(
                bridge,
                "read",
                side_effect=[([copy.deepcopy(self.note)], "8"), ([withdrawn], "9")],
            ),
            patch.object(bridge, "put", side_effect=Conflict) as save,
        ):
            bridge.reconcile(None, self.root)
            save.assert_called_once()
            self.assertEqual(save.call_args.args[-1][0]["report"], {"job": "trial"})
        self.assertEqual(
            self.db.execute("SELECT resolution FROM feedback").fetchone()[0],
            "Withdrawn",
        )
        self.assertIsNone(self.db.execute("SELECT * FROM results").fetchone())
        with self.db:
            bridge.merge(self.db, [dict(self.note, version=3)])
            self.assertIsNone(
                self.db.execute("SELECT resolution FROM feedback").fetchone()[0]
            )
            with self.assertRaises(ValueError):
                bridge.merge(self.db, [withdrawn])

    def test_failed_sync_never_acknowledges(self):
        session = Mock()
        session.post.return_value.json.return_value = {
            "receivedMessages": [{"ackId": "1"}]
        }
        with (
            patch.object(bridge, "reconcile", side_effect=RuntimeError),
            self.assertRaises(RuntimeError),
        ):
            bridge.exchange(session, self.root)
        session.post.assert_called_once()

    def test_only_publish_complete_cloud_followups(self):
        with self.db:
            bridge.merge(self.db, [dict(self.note, report={"job": "trial"})])
        folder = self.root / "followup"
        folder.mkdir()
        clips = [
            {"key": "a", "job": "trial", "name": "drill"},
            {"key": "b", "job": "trial", "name": "drill"},
            {"key": "c", "job": "local", "name": "drill"},
        ]
        (folder / "index.json").write_text(json.dumps({"clips": clips}))
        with patch.object(bridge, "publish", side_effect=[{"a"}, {"a", "b"}]) as send:
            bridge.followups(self.root)
            self.assertFalse((folder / "cloud-published").exists())
            bridge.followups(self.root)
            bridge.followups(self.root)
            self.assertEqual(send.call_count, 2)
            self.assertEqual(send.call_args.kwargs["pairs"], {("trial", "drill")})

    def test_monotonic_wave_reset_and_active_playlist_followup_filter(self):
        with self.db:
            bridge.merge(self.db, [dict(self.note, id=1, clip="old-clip", report={"job": "old-job"})])
            # New wave assigns strictly higher remote id=2 after archival of old notes.
            wave2 = dict(
                self.note,
                id=2,
                request_id="b" * 36,
                clip="new-clip",
                scenario="new-drill",
                report={"job": "new-job"},
            )
            self.assertFalse(bridge.merge(self.db, [wave2]))
        (self.root / "playlist.json").write_text(json.dumps(["new-clip"]))
        folder = self.root / "followup"
        folder.mkdir()
        clips = [
            {"key": "old-fu", "job": "old-job", "name": "drill"},
            {"key": "new-fu", "job": "new-job", "name": "new-drill"},
        ]
        (folder / "index.json").write_text(json.dumps({"clips": clips}))
        with patch.object(bridge, "publish", return_value={"new-fu"}) as send:
            bridge.followups(self.root)
            send.assert_called_once()
            self.assertEqual(
                send.call_args.kwargs["pairs"], {("new-job", "new-drill")}
            )
