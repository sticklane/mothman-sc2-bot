import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import freeze
from parallel_practice import snapshot
from situation_study import study


class StudyTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.folder = self.root / "eval-loop/runtime/play/decisions"
        self.folder.mkdir(parents=True)
        (self.folder / "sync.lock").touch()
        (self.folder / "review.js").write_text('const REVIEW={"risk":{}}')
        (self.folder / "exposure.js").write_text(
            'const EXPOSURE={"ladder":[],"history":[],"rows":[]}'
        )

    def test_unfinished_review_cannot_be_saved(self):
        (self.folder / "pending").touch()
        with self.assertRaisesRegex(ValueError, "unfinished"):
            study(self.root, 10)

    def test_changed_exports_are_rejected(self):
        with (
            patch(
                "parallel_contacts.report",
                return_value={"source_sha256": {"exposure.js": "stale"}},
            ),
            self.assertRaisesRegex(ValueError, "sample changed"),
        ):
            study(self.root, 10)

    def test_snapshot_rejects_changes_and_paths(self):
        name = "candidate-test"
        path = self.root / name
        (path / "tools").mkdir(parents=True)
        (path / ".snapshot_meta.json").write_text(json.dumps({"rev_id": name}))
        (path / "identity.json").write_text(json.dumps(freeze.index(path)))
        self.assertEqual(snapshot(self.root, name), path)
        with self.assertRaises(ValueError):
            snapshot(self.root, "../outside")
        (path / "tools/runner.py").write_text("changed")
        with self.assertRaisesRegex(ValueError, "snapshot changed"):
            snapshot(self.root, name)
