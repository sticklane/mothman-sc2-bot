import json
import tempfile
import unittest
from pathlib import Path

import vision_report
from loop import digest


class ReportTests(unittest.TestCase):
    def test_reject_unrelated_summary(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "windows.json").write_text("[]")
            (folder / "forecast.json").write_text(
                json.dumps({"inputs_sha256": digest(["other"])})
            )
            with self.assertRaisesRegex(ValueError, "do not match"):
                vision_report.page(folder)

    def test_hidden_until_published(self):
        from decision_review import index_page

        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            self.assertNotIn('href="vision.html"', index_page(folder))
            (folder / "vision.html").touch()
            self.assertIn('href="vision.html"', index_page(folder))
