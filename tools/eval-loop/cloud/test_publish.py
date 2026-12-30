"""Unit tests for latest-version-only GCS publishing, note archival, and monotonic IDs."""

from __future__ import annotations

import base64
import copy
import hashlib
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

CLOUD_DIR = Path(__file__).resolve().parent
EVAL_DIR = CLOUD_DIR.parent
for p in (str(CLOUD_DIR), str(EVAL_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import bridge
import drill_gallery
import publish as cloud_publish
from objects import MEDIA, NOTES, Conflict


class FakeResp:
    def __init__(self, payload, content_type="application/json"):
        self._payload = payload
        self.headers = {"Content-Type": content_type}

    @property
    def content(self):
        return self._payload if isinstance(self._payload, bytes) else json.dumps(self._payload).encode()

    def json(self):
        return copy.deepcopy(self._payload)


class FakeGCS:
    """In-memory generation-checked GCS store matching objects.{read,put}."""

    def __init__(self):
        self.buckets = {MEDIA: {}, NOTES: {}}
        self.gens = {MEDIA: {}, NOTES: {}}
        self.write_log = []

    def seed(self, bucket, name, value):
        self.buckets[bucket][name] = copy.deepcopy(value)
        self.gens[bucket][name] = str(int(self.gens[bucket].get(name, "0")) + 1)

    def read(self, session, bucket, name, default=None):
        if name not in self.buckets[bucket]:
            if default is not None:
                return copy.deepcopy(default), "0"
            raise FileNotFoundError(f"{bucket}/{name}")
        return copy.deepcopy(self.buckets[bucket][name]), self.gens[bucket][name]

    def put(self, session, bucket, name, generation, data, mime="application/json"):
        current_gen = self.gens[bucket].get(name, "0")
        if str(generation) != str(current_gen):
            raise Conflict(f"{bucket}/{name}: expected gen {current_gen}, got {generation}")
        self.buckets[bucket][name] = copy.deepcopy(data)
        self.gens[bucket][name] = str(int(current_gen) + 1)
        self.write_log.append((bucket, name))
        if isinstance(data, bytes):
            md5 = base64.b64encode(hashlib.md5(data, usedforsecurity=False).digest()).decode()
            return {"name": name, "md5Hash": md5}
        return {"name": name}


class PublishLatestOnlyTests(unittest.TestCase):
    def _make_local_handler(self, index_doc, state_doc, media_blobs):
        def fake_local(path):
            if path == "/index":
                return FakeResp(index_doc)
            if path == "/state":
                return FakeResp(state_doc)
            if path.startswith("/media/"):
                name = path.removeprefix("/media/")
                ctype = "image/jpeg" if name.endswith(".jpg") else "image/webp"
                return FakeResp(media_blobs[name], content_type=ctype)
            raise AssertionError(f"unexpected local path: {path}")

        return fake_local

    def test_playlist_publish_replaces_library_archives_old_notes_and_sets_watermark(self):
        gcs = FakeGCS()
        gcs.seed(
            MEDIA,
            "library.json",
            {
                "clips": [{"key": "old1", "name": "v26-drill", "position": 1}],
                "ready": {"old1": {"first": 20, "last": 40, "step": 2, "bytes": 4}},
                "files": {"old1.jpg": "media/" + "a" * 64 + ".jpg"},
                "views": {"old1-2": {"first": 20, "last": 40, "step": 2, "bytes": 4}},
                "scenarios": {},
            },
        )
        gcs.seed(
            NOTES,
            "notes.json",
            [
                {"id": 9, "clip": "new1", "owner": "u1", "body": "active wave note"},
                {"id": 7, "clip": "old1", "owner": "u1", "body": "retired wave note 2"},
                {"id": 1, "clip": "old1", "owner": "u1", "body": "retired wave note 1"},
            ],
        )

        blobs = {
            "new1.jpg": b"jpg-new1",
            "new1.webp": b"webp-new1",
            "new1-2.webp": b"webp-view2",
        }
        index_doc = {
            "clips": [
                {"key": "old1", "name": "v26-drill", "rev": "v2.6"},
                {"key": "new1", "name": "v33-drill", "rev": "v3.3", "position": 5},
            ],
            "scenarios": {"v33-drill": "v3.3 Drill"},
        }
        state_doc = {
            "ready": {
                "old1": {"first": 20, "last": 40, "step": 2, "bytes": 4},
                "new1": {"first": 20, "last": 40, "step": 2, "bytes": len(blobs["new1.webp"])},
            },
            "views": {
                "old1-2": {"first": 20, "last": 40, "step": 2, "bytes": 4},
                "new1-2": {"first": 20, "last": 40, "step": 2, "bytes": len(blobs["new1-2.webp"])},
            },
        }

        with (
            patch.object(cloud_publish, "client", return_value=object()),
            patch.object(cloud_publish, "local", side_effect=self._make_local_handler(index_doc, state_doc, blobs)),
            patch.object(cloud_publish, "inventory", return_value={}),
            patch.object(cloud_publish, "read", side_effect=gcs.read),
            patch.object(cloud_publish, "put", side_effect=gcs.put),
            patch.object(cloud_publish, "publish_elo"),
            patch.object(cloud_publish, "publish_state"),
        ):
            published = cloud_publish.publish("playlist", 2)

        self.assertEqual(published, {"new1"})
        lib = gcs.buckets[MEDIA]["library.json"]
        self.assertEqual([c["key"] for c in lib["clips"]], ["new1"])
        self.assertEqual(lib["clips"][0]["position"], 1)
        self.assertEqual(set(lib["ready"]), {"new1"})
        self.assertEqual(set(lib["views"]), {"new1-2"})
        self.assertEqual(set(lib["files"]), {"new1.jpg", "new1.webp", "new1-2.webp"})
        self.assertEqual(lib["min_note_id"], 9)

        # Retired notes archived cleanly; active notes.json pruned; watermark written BEFORE prune.
        active_notes = gcs.buckets[NOTES]["notes.json"]
        self.assertEqual([n["id"] for n in active_notes], [9])
        meta = gcs.buckets[NOTES]["notes_meta.json"]
        self.assertEqual(meta["min_note_id"], 9)
        archive_key = meta["last_archive"]
        self.assertTrue(archive_key.startswith("archive/notes-"))
        self.assertEqual(
            [n["id"] for n in gcs.buckets[NOTES][archive_key]],
            [7, 1],
        )
        meta_idx = gcs.write_log.index((NOTES, "notes_meta.json"))
        notes_idx = gcs.write_log.index((NOTES, "notes.json"))
        self.assertLess(meta_idx, notes_idx)

    def test_wave_reset_monotonic_watermark_avoids_bridge_collision(self):
        gcs = FakeGCS()
        wave1_notes = [
            {
                "id": 1,
                "version": 1,
                "request_id": "a" * 36,
                "name": "d1",
                "clip": "old1",
                "loop": 24,
                "created": 100,
                "body": "wave 1 note 1",
                "context": {},
                "scenario": "d1",
                "basis": "chosen",
                "resolution": None,
                "report": None,
            },
            {
                "id": 5,
                "version": 1,
                "request_id": "b" * 36,
                "name": "d2",
                "clip": "old1",
                "loop": 28,
                "created": 101,
                "body": "wave 1 note 2",
                "context": {},
                "scenario": "d2",
                "basis": "chosen",
                "resolution": None,
                "report": None,
            },
        ]
        gcs.seed(NOTES, "notes.json", wave1_notes)

        with tempfile.TemporaryDirectory() as tmp:
            db = drill_gallery.connect(Path(tmp))
            self.addCleanup(db.close)
            with db:
                bridge.merge(db, copy.deepcopy(wave1_notes))

            with (
                patch.object(cloud_publish, "read", side_effect=gcs.read),
                patch.object(cloud_publish, "put", side_effect=gcs.put),
            ):
                watermark, dropped, _ = cloud_publish.reconcile_cloud_notes(
                    object(), {"wave2_clip"}
                )
            self.assertEqual(watermark, 5)
            self.assertEqual(dropped, 2)
            self.assertEqual(gcs.buckets[NOTES]["notes.json"], [])
            self.assertEqual(gcs.buckets[NOTES]["notes_meta.json"]["min_note_id"], 5)

            # First wave-2 note starts at watermark + 1 = 6 and merges cleanly without conflict.
            wave2_note = dict(
                wave1_notes[0],
                id=watermark + 1,
                request_id="c" * 36,
                clip="wave2_clip",
                body="wave 2 note",
            )
            with db:
                self.assertFalse(bridge.merge(db, [wave2_note]))
                bodies = [
                    r[0] for r in db.execute("SELECT body FROM notes ORDER BY id")
                ]
            self.assertEqual(bodies, ["wave 1 note 2", "wave 1 note 1", "wave 2 note"])

    def test_latest_rev_scoping_and_followup_only_accepts_active_parent_notes(self):
        gcs = FakeGCS()
        gcs.seed(
            MEDIA,
            "library.json",
            {
                "clips": [{"key": "new1", "name": "d1", "rev": "v3.3"}],
                "ready": {"new1": {"first": 20, "last": 40, "step": 2, "bytes": 4}},
                "files": {},
                "views": {},
                "scenarios": {},
            },
        )
        gcs.seed(
            NOTES,
            "notes.json",
            [
                {
                    "id": 10,
                    "clip": "new1",
                    "scenario": "active-s",
                    "resolution": None,
                    "report": {"job": "j-active"},
                },
                {
                    "id": 2,
                    "clip": "retired-clip",
                    "scenario": "stale-s",
                    "resolution": None,
                    "report": {"job": "j-stale"},
                },
            ],
        )
        blobs = {
            "f-active.jpg": b"jpg1",
            "f-active.webp": b"webp1",
            "f-stale.jpg": b"jpg2",
            "f-stale.webp": b"webp2",
            "v33.jpg": b"jpg3",
            "v33.webp": b"webp3",
        }
        index_doc = {
            "clips": [
                {"key": "old-clip", "name": "d0", "rev": "v3.2", "position": 1},
                {"key": "v33", "name": "d1", "rev": "v3.3", "position": 2},
                {"key": "f-active", "name": "active-s", "job": "j-active"},
                {"key": "f-stale", "name": "stale-s", "job": "j-stale"},
            ],
            "scenarios": {},
        }
        state_doc = {
            "ready": {
                k.split(".")[0]: {"first": 20, "last": 40, "step": 2, "bytes": len(v)}
                for k, v in blobs.items()
                if k.endswith(".webp")
            }
            | {"old-clip": {"first": 20, "last": 40, "step": 2, "bytes": 4}},
            "views": {},
        }

        with (
            patch.object(cloud_publish, "client", return_value=object()),
            patch.object(cloud_publish, "local", side_effect=self._make_local_handler(index_doc, state_doc, blobs)),
            patch.object(cloud_publish, "inventory", return_value={}),
            patch.object(cloud_publish, "read", side_effect=gcs.read),
            patch.object(cloud_publish, "put", side_effect=gcs.put),
            patch.object(cloud_publish, "publish_elo"),
            patch.object(cloud_publish, "publish_state"),
        ):
            # Followup ignores stale parent notes whose clip is not in active library.json.
            fu = cloud_publish.publish("followup", 2)
            self.assertEqual(fu, {"f-active"})
            self.assertEqual(
                {c["key"] for c in gcs.buckets[MEDIA]["library.json"]["clips"]},
                {"new1", "f-active"},
            )

            # --latest-rev filters strictly to matching wave revision.
            pl = cloud_publish.publish("playlist", 2, latest_rev="v3.3")
            self.assertEqual(pl, {"v33"})
            self.assertEqual(
                [c["key"] for c in gcs.buckets[MEDIA]["library.json"]["clips"]],
                ["v33"],
            )


if __name__ == "__main__":
    unittest.main()
