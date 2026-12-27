import json
import tempfile
import unittest
from pathlib import Path

import drill_gallery
import tactics


class LiveTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.runner = drill_gallery.arena()

    def test_rotation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = root / "bots"
            folder.mkdir()
            (folder / "roster.json").write_text(
                json.dumps(
                    [
                        {"name": name, "race": race}
                        for name, race in (("one", "Z"), ("two", "R"), ("three", "P"))
                    ]
                )
            )

            def draw(seed):
                return self.runner.live_rival(root, "Zerg", seed, "duel")

            self.assertEqual(draw(1), draw(1))
            self.assertEqual({draw(i) for i in range(32)}, {"one", "two"})
            (root / "live-rivals.json").write_text(
                json.dumps({"by_race": {"Zerg": []}, "by_scenario": {}})
            )
            with self.assertRaises(ValueError):
                draw(1)
            (folder / "one").mkdir()
            code = folder / "one" / "bot"
            code.write_text("first")
            before = self.runner.rival_digest(root, "one")
            code.write_text("second")
            self.assertNotEqual(before, self.runner.rival_digest(root, "one"))

    def test_exclude_inactive(self):
        row = {
            "race": "Protoss",
            "enemy_race": "Zerg",
            "rival_sha256": "abc",
            "p1_ability_accepted": {"23": 1},
        }
        report = {"opponent_mode": "self"}
        self.assertEqual(tactics._verdict(report, row)[0], "excluded")
        row.update(rival_accepted=1, end_reason="no_damage_stalemate")
        self.assertEqual(tactics._verdict(report, row)[0], "excluded")
        row.update(p1_ability_accepted={}, end_reason="ko")
        self.assertEqual(tactics._verdict(report, row)[0], "excluded")

    def test_default_plan_covers_entire_catalog(self):
        import live_roles

        catalog = json.loads(
            (Path(__file__).resolve().parents[1] / "arena-scenarios.json").read_bytes()
        )
        roster = [{"name": f"player{n}", "race": "R"} for n in range(4)]
        rows = list(live_roles.fixtures(roster, catalog["scenarios"]))
        self.assertEqual(
            [r["case"] for r in rows], [s["id"] for s in catalog["scenarios"]]
        )
        self.assertTrue(all(r["first"] != r["second"] for r in rows))
        more = list(live_roles.fixtures(roster, catalog["scenarios"], cycle=1))
        self.assertTrue(all(r["first"] != m["first"] for r, m in zip(rows, more)))
        with self.assertRaises(ValueError):
            list(live_roles.fixtures(roster[:1], catalog["scenarios"]))

    def test_custom_plan_keeps_real_compatible_controllers(self):
        import live_roles

        roster = [{"name": "a", "race": "P"}, {"name": "b", "race": "Z"}]
        cases = [{"id": "one", "our_race": "Protoss", "enemy_race": "Zerg"}]
        row = {"case": "one", "seed": 1, "first": "a", "second": "b"}
        live_roles.validate_plan([row], roster, cases)
        for change in ({"first": "b"}, {"case": "unknown"}, {"seed": 0},
                       {"second": "MicroDummy"}, {"second": "a", "first": "b"}):
            with self.assertRaises(ValueError):
                live_roles.validate_plan([row | change], roster, cases)

    def test_film_requests_allow_verified_clips_only(self):
        from unittest.mock import patch

        queue = drill_gallery.FilmRequests(Path("."))
        with self.assertRaises(ValueError):
            queue.request({"key": "archived"})
        row = {"key": "checked", "checked": True, "controllers": ["A", "B"]}
        with patch.object(queue.pool, "submit") as submit:
            queue.request(row)
            queue.request(row)
            submit.assert_called_once()
        self.assertEqual(queue.snapshot()["checked"], "pending")
