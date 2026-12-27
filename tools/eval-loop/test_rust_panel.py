import json
import tempfile
import unittest
from pathlib import Path

import health
from rust_panel import _defenders, panel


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

    def test_excluded_entries_do_not_display_outcomes(self):
        from rust_panel import _evidence

        trial = {"id": "test", "rival": "bot", "excluded": ["no orders"]}
        page = _evidence({"entries": [], "excluded_entries": [trial]}, "review.json")
        self.assertIn("test vs bot", page)
        self.assertIn("Excluded. no orders", page)
        self.assertNotIn("Survivors", page)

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

    def test_workerless_objective_visible_after_withdrawal(self):
        previous = {
            "p2_start_types": {"spine-crawler": 1, "zergling": 3},
            "p2_end_types": {},
            "enemy_workers_killed": 0,
        }
        current = dict(previous, p2_end_types={"spine-crawler": 1})
        result = _defenders(previous, current)
        self.assertIn("spine crawler 0 → 1", result)
        self.assertIn("zergling 0 → 0", result)
        self.assertNotIn("Workers killed", result)

    def test_completed_entry_batch_displays_all_four_pairs(self):
        run = self.root / "runs/entry-rust"
        run.mkdir(parents=True)
        cases = (
            ("entry-tanuki", "Persephone", "Mothman-PR", 1, 3, 4, 4),
            ("entry-lorem", "Ley Lines", "Mothman-PR", 6, 6, 8, 8),
            ("entry-zuli-spine", "Ley Lines", "Mothman-ZR", 3, 8, 2, 4),
            ("entry-zuli-mobile", "Ley Lines", "Mothman-ZR", 5, 6, 5, 7),
        )
        entries = [
            {
                "id": name,
                "map": map_name,
                "profile": profile,
                "archives": {
                    "previous": f"{profile}-previous",
                    "candidate": f"{profile}-candidate",
                },
                "previous": {"p1_alive_cnt": old, "enemy_workers_killed": old_workers},
                "candidate": {"p1_alive_cnt": new, "enemy_workers_killed": new_workers},
            }
            for name, map_name, profile, old, new, old_workers, new_workers in cases
        ]
        result = {
            "revision": "plan",
            "entry_revision": "four-cases",
            "number": 2,
            "entries": entries,
        }
        (run / "comparison.json").write_text(json.dumps(result))
        self.state["rust_practice"]["entry_revision"] = "four-cases"
        self.state["jobs"]["rust"] = {
            "revision": "plan",
            "count": 3,
            "latest": str(run),
        }

        html = panel(self.state, self.root)
        self.assertIn("3 of 3 batches complete", html)
        self.assertIn('href="runs/entry-rust/comparison.json"', html)
        self.assertEqual(html.count("<li>"), 4)
        for name, map_name, profile, old, new, old_workers, new_workers in cases:
            self.assertIn(
                f"<li>{name} · {map_name} · {profile} · "
                f"Survivors {old} → {new} · Workers killed {old_workers} → {new_workers}</li>",
                html,
            )


if __name__ == "__main__":
    unittest.main()
