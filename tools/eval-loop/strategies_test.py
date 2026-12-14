import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace

import strategies


class StrategyInventoryTest(unittest.TestCase):
    def test_declared_matchup_does_not_override_selector_wiring(self):
        rows = {
            row["id"]: row for row in strategies._playbooks(strategies.DEFAULT_REPO)
        }
        proxy = rows["pvt-proxy-4gate-zealot-stalker"]
        charge = rows["pvz-32p-8gate-chargelot-prism"]
        self.assertEqual(proxy["declared"]["matchup"], "PvT")
        self.assertTrue(proxy["registered"])
        self.assertEqual(
            {route["mode"] for route in proxy["wired"]}, {"explicit-cheese-profile"}
        )
        self.assertEqual(charge["declared"]["matchup"], "PvZ")
        self.assertEqual(
            {
                route["matchup"]
                for route in charge["wired"]
                if route["mode"] == "auto-cheese"
            },
            {"PvZ", "PvT"},
        )
        self.assertIn("zealot", charge["midgame_handoff"]["composition_weights"])
        self.assertEqual(
            charge["midgame_handoff"]["activation"], "(all-steps-started?)"
        )
        self.assertIsNone(charge["observed"])

    def test_replay_aliases_and_unclassified_sides(self):
        classifier = SimpleNamespace(
            SCENARIO_IDS=("macro-3base",),
            MATCHUPS=("PvP",),
            MATCHUP_SCENARIO_META={"PvP": {"macro-3base": ("Macro", "Three bases")}},
        )
        with TemporaryDirectory() as directory:
            root = Path(directory)
            first, alias = root / "first.SC2Replay", root / "alias.SC2Replay"
            first.write_bytes(b"same replay")
            alias.write_bytes(first.read_bytes())
            reference, labels = root / "pro.jsonl", root / "labels.json"
            rows = [
                {"replay_path": str(path), "pid": player, "matchup": "PvP"}
                for path in (first, alias)
                for player in (1, 2)
            ]
            reference.write_text("\n".join(map(json.dumps, rows)), encoding="utf-8")
            labels.write_text(
                json.dumps(
                    [
                        {
                            "replay": alias.name,
                            "pid": 1,
                            "matchup": "PvP",
                            "cohort": "pro_corpus",
                            "scenario_bucket": "macro-3base",
                        }
                    ]
                ),
                encoding="utf-8",
            )
            observed, summary = strategies._pro_observations(
                reference, labels, classifier
            )

        self.assertEqual(summary["pro_input_rows"], 4)
        self.assertEqual(summary["pro_replays"], 1)
        self.assertEqual(summary["pro_sides"], 2)
        self.assertEqual(summary["pro_classified_sides"], 1)
        self.assertEqual(summary["pro_unclassified_sides"], 1)
        self.assertEqual(
            {row["id"]: row["observed_sides"] for row in observed["PvP"]},
            {"macro-3base": 1, "unclassified": 1},
        )


if __name__ == "__main__":
    unittest.main()
