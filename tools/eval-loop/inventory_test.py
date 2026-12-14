import json
import tempfile
import unittest
from pathlib import Path

from inventory import build


class InventoryTests(unittest.TestCase):
    def test_source_inventory_distinguishes_exact_prefix_and_missing(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            for path in ("lib/tactics", "lib/plan", "tools", "tests"):
                (repo / path).mkdir(parents=True, exist_ok=True)
            rows = [
                {
                    "id": "sc2-test-p01-shield",
                    "our_race": "Terran",
                    "enemy_race": "Zerg",
                    "category": "defense",
                    "tier": "canonical",
                    "fast_core": True,
                    "description": "Test",
                    "patterns": ["shield"],
                },
                {
                    "id": "sc2-test-p01-wall",
                    "our_race": "Zerg",
                    "enemy_race": "Terran",
                    "category": "defense",
                    "tier": "regression",
                    "fast_core": False,
                    "description": "Test",
                },
            ]
            (repo / "tools/arena-scenarios.json").write_text(
                json.dumps(
                    {
                        "schema_version": 1,
                        "scenarios": rows,
                    }
                ),
                encoding="utf-8",
            )
            (repo / "lib/tactics/first.rkt").write_text(
                "#lang racket/base\n; sc2-test-p01-shield and sc2-test-p01\n"
                "; (provide bogus)\n(provide evaluate (struct-out state))\n",
                encoding="utf-8",
            )
            (repo / "lib/plan/second.rkt").write_text(
                "#lang racket/base\n(provide plan)\n",
                encoding="utf-8",
            )
            (repo / "tests/first-test.rkt").write_text(
                '#lang racket/base\n(require "../lib/tactics/first.rkt")\n',
                encoding="utf-8",
            )
            inventory = build(repo)

        self.assertEqual(len(inventory["matchups"]), 9)
        self.assertEqual(
            inventory["matchups"]["TvZ"]["by_category"]["defense"],
            ["sc2-test-p01-shield"],
        )
        self.assertEqual(
            inventory["matchups"]["ZvT"]["scenario_ids"], ["sc2-test-p01-wall"]
        )
        shield, wall = inventory["scenarios"]
        self.assertEqual(shield["tags"], ["shield"])
        self.assertEqual(
            shield["source_links"], [{"path": "lib/tactics/first.rkt", "line": 2}]
        )
        self.assertEqual(wall["source_links"], [])
        plan, tactics = inventory["modules"]
        self.assertEqual(plan["coverage_status"], "no-reference-found")
        self.assertEqual(tactics["coverage_status"], "explicit-reference")
        self.assertEqual(
            [export["name"] for export in tactics["exports"]], ["evaluate", "state"]
        )
        self.assertEqual(
            tactics["possible_scenario_links"][0]["candidate_ids"],
            ["sc2-test-p01-shield", "sc2-test-p01-wall"],
        )
        self.assertEqual(
            tactics["test_import_locations"],
            [{"path": "tests/first-test.rkt", "line": 2}],
        )


if __name__ == "__main__":
    unittest.main()
