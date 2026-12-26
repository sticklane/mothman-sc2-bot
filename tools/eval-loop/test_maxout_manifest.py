import hashlib
import json
import sqlite3
import tempfile
import unittest
from contextlib import closing
from pathlib import Path

from maxout_manifest import manifest


class ManifestTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.runtime = self.root / "runtime"
        self.validation = hashlib.sha256(b"validation").hexdigest()
        self.train = hashlib.sha256(b"train").hexdigest()
        self.advisor = self.runtime / "pro-advisor"
        self.advisor.mkdir(parents=True)
        self.splits(
            "validation",
            [self.sample(self.validation, 1), self.sample(self.validation, 2)],
        )
        self.splits("train", [self.sample(self.train, 1)])

    def sample(self, sha, side):
        return {"replay": sha, "side": side, "tick": 672}

    def splits(self, split, rows):
        (self.advisor / f"{split}.json").write_text(json.dumps(rows))

    def pack(self, sha, data, cohort="Tournament"):
        path = self.root / "inputs/pro-packs" / cohort / f"{sha}.SC2Replay"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    def archive(self, sha, source):
        play = self.runtime / "play"
        decisions = play / "decisions"
        decisions.mkdir(parents=True)
        with closing(sqlite3.connect(decisions / "decisions.sqlite")) as db, db:
            db.execute("CREATE TABLE games (sha, source, split, error)")
            db.execute("INSERT INTO games VALUES (?, ?, 'train', '')", (sha, source))
        good = self.root / "pro_corpus" / "replay.SC2Replay"
        good.parent.mkdir()
        good.write_bytes(b"train")
        with closing(sqlite3.connect(play / "archive.sqlite")) as db, db:
            db.execute("CREATE TABLE files (path, sha)")
            db.executemany(
                "INSERT INTO files VALUES (?, ?)",
                [
                    (str(self.root / "absent.SC2Replay"), sha),
                    (str(good), sha),
                ],
            )
        return good

    def test_resolves_packs_and_approved_archive_by_hash(self):
        self.pack(self.validation, b"wrong", "A bad copy")
        valid = self.pack(self.validation, b"validation")
        self.pack(self.train, b"wrong")
        archived = self.archive(self.train, "pro")
        self.assertEqual(
            manifest(self.runtime),
            [
                {
                    "sha": self.validation,
                    "path": str(valid),
                    "split": "validation",
                    "cohort": "Tournament",
                },
                {
                    "sha": self.train,
                    "path": str(archived),
                    "split": "train",
                    "cohort": "pro_corpus",
                },
            ],
        )

    def test_reports_missing_and_ignores_unapproved_archive(self):
        self.pack(self.validation, b"validation")
        self.archive(self.train, "ladder")
        with self.assertRaisesRegex(ValueError, self.train):
            manifest(self.runtime)

    def test_rejects_duplicate_sample(self):
        row = self.sample(self.train, 1)
        self.splits("train", [row, row])
        with self.assertRaisesRegex(ValueError, "Duplicate train sample"):
            manifest(self.runtime)

    def test_rejects_overlap_between_different_sides(self):
        self.splits("train", [self.sample(self.validation, 2)])
        with self.assertRaisesRegex(ValueError, "both splits"):
            manifest(self.runtime)
