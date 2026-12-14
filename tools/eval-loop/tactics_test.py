import json
import tempfile
import unittest
from pathlib import Path

from tactics import summarize


def report(*rows, **overrides):
    return {
        "mode": "duel",
        "opponent_mode": "dummy",
        "engine": "SC2_x64_Base75689",
        "map": "AcropolisAIE.SC2Map",
        "commit_id": "candidate",
        "scenarios": rows,
        **overrides,
    }


def scenario(sid="runby", **overrides):
    return {
        "id": sid,
        "race": "Protoss",
        "enemy_race": "Zerg",
        "category": "runby-defense",
        "scoring_mode": "mineral-defense",
        "terrain": "mineral-line-harass",
        "p1_spec": "12 probe",
        "p2_spec": "6 zergling",
        "p1_start_types": {"probe": 12},
        "p2_start_types": {"zergling": 6},
        "winner": "MicroDummy",
        "win_type": "econ_fail",
        "end_reason": "mineral_defense_complete",
        "net_econ_score": 400,
        "pass_net_econ_min": 480,
        "workers_lost": 3,
        **overrides,
    }


class TacticsTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)

    def write(self, doc, name="report"):
        path = self.directory / f"{name}.json"
        path.write_text(json.dumps(doc), encoding="utf-8")
        return path

    def pair(self, candidate, baseline):
        return summarize(self.write(candidate), self.write(baseline, "baseline"))

    def test_economy_diagnostics_and_revision_delta(self):
        baseline = report(scenario(), commit_id="baseline")
        candidate = report(
            scenario(winner="Mothman", win_type="econ_pass", net_econ_score=490)
        )
        [row] = self.pair(candidate, baseline)
        self.assertEqual(
            (row["result"], row["baseline_result"], row["delta"]), ("win", "loss", 1)
        )
        self.assertIn("net economy 490/480", row["diagnostic"])
        self.assertEqual(row["baseline_provenance"]["commit_id"], "baseline")
        self.assertEqual(len(row["provenance"]["sha256"]), 64)

    def test_missing_fault_and_capped_combat(self):
        capped = scenario(
            scoring_mode="combat", win_type="points", end_reason="max_loops"
        )
        candidate = report(capped, scenario("fault", timed_out=True), scenario("new"))
        baseline = report(capped, scenario("fault"), scenario("missing"))
        rows = {row["id"]: row for row in self.pair(candidate, baseline)}
        self.assertEqual(rows["runby"]["delta"], 0)
        for sid in ("fault", "missing", "new"):
            self.assertIsNone(rows[sid]["delta"])
        self.assertEqual(rows["fault"]["result"], "fault")
        self.assertEqual(rows["missing"]["result"], "missing")
        self.assertEqual(rows["new"]["baseline_result"], "missing")

    def test_mismatch_blocks_delta(self):
        for candidate, message in (
            (
                report(
                    scenario(pass_net_econ_min=350),
                ),
                "pass_net_econ_min",
            ),
            (report(scenario(), map="Different.SC2Map"), "map"),
            (report(scenario(), commit_id=""), "provenance"),
            (report(scenario(), debug_errors=["failed debug spawn"]), "fault"),
        ):
            with self.subTest(message=message):
                [row] = self.pair(candidate, report(scenario()))
                self.assertIsNone(row["delta"])
                self.assertIn(message, row["diagnostic"])

    def test_self_play_revision_changes_both_players(self):
        duel = scenario(winner="Mothman-P2")
        [row] = self.pair(
            report(duel, opponent_mode="self"),
            report(duel, opponent_mode="self", commit_id="baseline"),
        )
        self.assertEqual(row["result"], "loss")
        self.assertIsNone(row["delta"])
        self.assertIn("self-play opponent", row["diagnostic"])

    def test_duplicate_ids_fail(self):
        with self.assertRaisesRegex(ValueError, "duplicate scenario"):
            summarize(self.write(report(scenario(), scenario())))


if __name__ == "__main__":
    unittest.main()
