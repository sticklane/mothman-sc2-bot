import json
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch

import drill_catalog as dc


def scenario(name, **kwargs):
    return dict(id=name, our_race="Protoss", enemy_race="Zerg", **kwargs)


def save(file, *rows):
    file.parent.mkdir(parents=True, exist_ok=True)
    file.write_text(json.dumps({"scenarios": rows}))


class CatalogTest(TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.runtime = Path(temp.name) / "eval-loop/runtime"
        self.checks = self.runtime / "checks"
        self.run = self.checks / "run"
        self.run.mkdir(parents=True)
        self.clip = {
            "name": "clash",
            "collection": "Additional",
            "race": "Protoss",
            "enemy": "Zerg",
            "map": "Recorded.SC2Map",
            "report": str(self.run / "stream.jsonl"),
        }
        self.index = self.runtime / "drill-gallery/index.json"
        self.index.parent.mkdir()
        self.index.write_text(json.dumps({"clips": [self.clip]}))
        self.tools = Path(temp.name) / "tools"
        save(self.tools / "arena.json", scenario("current"))
        sources = patch.object(dc, "SOURCES", ("arena.json",))
        sources.start()
        self.addCleanup(sources.stop)

    def test_mining_counts_include_implicit_bases_and_keep_rushing_workers_separate(self):
        arena = dc.arena_module()
        drill = scenario("miners", description="Line", scoring_mode="mineral-defense",
                         p1_units=[["probe", 12, 0, 0]], p2_units=[["zergling", 6, 9, 0]])
        file = self.tools / "workers.json"
        save(file, drill, dict(drill, id="rush", p2_units=[["drone", 8, 9, 0]]),
             dict(drill, id="control", scoring_mode="combat"))
        cases = arena.load_scenarios(str(file))
        self.assertEqual(dc.worker_starts(arena, cases),
                         {"all_mining": 1, "mixed": 1, "no_mining": 1})

    def test_prefer_repo_and_keep_recorded_map(self):
        save(self.run / "fronts.json", scenario("clash", max_loops=80))
        data = dc.build(self.runtime, self.tools)
        self.assertEqual(data["maps"]["clash"], "Recorded.SC2Map")
        save(self.tools / "arena.json", scenario("clash", max_loops=120))
        data = dc.build(self.runtime, self.tools)
        self.assertEqual(data["scenarios"], [scenario("clash", max_loops=120)])
        self.assertIn("clash", data["superseded"])
        self.assertEqual(data["maps"]["clash"], dc.DEFAULT_MAP)

    def test_conflicting_sources_require_original_command(self):
        source = self.run / "cases.json"
        save(source, scenario("clash", max_loops=80))
        save(self.run / "other.json", scenario("clash", max_loops=40))
        data = dc.build(self.runtime, self.tools)
        self.assertIn("ambiguous", data["excluded"]["clash"]["reason"])
        (self.run / "command.json").write_text(
            json.dumps(["-v", f"{source}:/harness/custom-scenarios.json:ro"])
        )
        data = dc.build(self.runtime, self.tools)
        self.assertEqual(data["sources"]["clash"], str(source))

    def test_reject_missing_or_wrong_matchup_without_guessing(self):
        self.assertIn("clash", dc.build(self.runtime, self.tools)["excluded"])
        save(self.run / "cases.json", dict(scenario("clash"), enemy_race="Terran"))
        self.assertIn(
            "matchup", dc.build(self.runtime, self.tools)["excluded"]["clash"]["reason"]
        )

    def test_exclude_invalid_fights(self):
        save(self.run / "cases.json", scenario("clash", fights=[]))
        data = dc.build(self.runtime, self.tools)
        self.assertNotIn("clash", data["maps"])
        self.assertIn("fights", data["excluded"]["clash"]["reason"])

    def test_migrate_only_anchored_legacy_pairs(self):
        wave = [32, 1, 2]
        row = scenario("raid", p2_raid_pairs=[wave])
        self.assertIs(dc.migrate(row), row)
        anchor = dict(row, p2_breach=["run", 6, 0], breach_anchor=[60, 68])
        self.assertEqual(dc.migrate(anchor)["breach_arrivals"], [wave, wave])
        self.assertIn("p2_raid_pairs", anchor)
        with self.assertRaises(ValueError):
            dc.migrate(dict(anchor, breach_arrivals=[wave]))

    def test_disjoint_variants_ignore_duplicate_reviews(self):
        save(self.run / "cases.json", scenario("current"), scenario("clash"))
        save(self.run / "on/cases.json", scenario("clash", p1_upgrades=["Charge"]))
        save(self.run / "off/cases.json", scenario("clash", reference="new review"))
        data = dc.expansion(
            self.runtime, {"maps": {"current": dc.DEFAULT_MAP}, "excluded": {}}
        )
        self.assertEqual(len(data["scenarios"]), 2)
        self.assertEqual(list(data["variants"].values()), ["clash"])
        self.assertNotIn("current", data["maps"])
        self.assertCountEqual(data["maps"], data["defaulted_map"])
