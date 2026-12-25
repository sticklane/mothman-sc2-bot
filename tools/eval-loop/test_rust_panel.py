import json
import tempfile
import unittest
from pathlib import Path

import health
from rust_panel import panel


class RustPanelTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.state = {
            "rust_practice": {
                "revision": "plan",
                "source": "0123456789abcdef",
                "batches": 3,
            },
            "jobs": {},
            "active": {},
        }

    def test_dashboard_uses_rust_source_and_hides_retired_schedule(self):
        self.state.update(
            revision="obsolete", heartbeat="2026-12-25T22:00:00Z", status="running"
        )
        (self.root / "release").mkdir()
        (self.root / "release/status.json").write_text(
            json.dumps({"message": "Building legacy packages", "at": "yesterday"})
        )
        (self.root / "rating-trends.html").touch()
        health.render(self.state, {"sc2": ["drill"]}, self.root)
        page = (self.root / "index.html").read_text()
        self.assertIn("Rust practice · 0123456789ab", page)
        self.assertIn('href="#rust-practice"', page)
        self.assertIn('href="rating-trends.html"', page)
        self.assertNotIn("obsolete", page)
        self.assertNotIn("Test schedule", page)
        self.assertNotIn("Building legacy packages", page)

    def test_disabled_and_queued(self):
        self.assertEqual(panel({}, self.root), "")
        self.assertIn("0 of 3 batches complete · Queued", panel(self.state, self.root))

    def test_active_progress_ignores_previous_plan_count(self):
        self.state["jobs"]["rust"] = {"revision": "old", "count": 3}
        run = self.root / "runs/active-rust"
        pair = run / "Mothman-P/pair.json"
        pair.parent.mkdir(parents=True)
        pair.write_text("{}")
        self.state["active"]["sc2"] = {"lane": "rust", "number": 0, "path": str(run)}

        html = panel(self.state, self.root)
        self.assertIn("0 of 3 batches complete", html)
        self.assertIn("Running batch 1 · 1 matched profiles", html)

    def test_latest_batch_links_and_labels_metrics(self):
        run = self.root / "runs/first batch"
        run.mkdir(parents=True)
        pair = {
            "profile": "Mothman-P",
            "race": "Protoss",
            "map": "<Map>",
            "opponent": "Terran",
            "seed": 37,
            "change": {"tick": 123},
            "comparison_tick": 6272,
            "supply": [34, 35],
            "before": {
                "trade": -123,
                "enemy": {"worker_losses": 3},
                "apm": {"replay_apm": 99},
            },
            "after": {
                "trade": 108,
                "enemy": {"worker_losses": 4},
                "apm": {"replay_apm": 119},
            },
        }
        result = {
            "revision": "plan",
            "source": "0123456789abcdef",
            "number": 0,
            "pairs": [pair],
        }
        (run / "comparison.json").write_text(json.dumps(result))
        self.state["jobs"]["rust"] = {
            "revision": "plan",
            "count": 1,
            "latest": str(run),
        }

        html = panel(self.state, self.root)
        for value in (
            "1 of 3 batches complete",
            "Opening batch 1",
            "Orders changed in 1 of 1 matched openings",
            "99 → 119",
            'href="runs/first%20batch/comparison.json"',
            "&lt;Map&gt; vs Terran, seed 37",
            "Enemy workers killed",
            "Estimated net trade",
            "Loop 123",
            "6,272",
            "34 → 35",
            "3 → 4",
            "-123 → 108",
        ):
            self.assertIn(value, html)


if __name__ == "__main__":
    unittest.main()
