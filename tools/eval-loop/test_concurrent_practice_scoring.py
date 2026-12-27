import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from drill_decision_audit import controller_evidence, qualify_batch
from drill_worker import qualify_combat_fronts
from tactics import summarize


def game(winner="Mothman-P1"):
    return {
        "id": "two-fronts", "race": "Protoss", "enemy_race": "Zerg",
        "category": "regression", "scoring_mode": "combat", "terrain": "open",
        "p1_spec": "2 stalker", "p2_spec": "2 roach",
        "p1_start_types": {"stalker": 2}, "p2_start_types": {"roach": 2},
        "opponent_mode": "self", "rival_sha256": "f" * 64, "p2_bot": "Rival",
        "p1_bot": "Mothman-P", "rival_accepted": 12, "p1_ability_accepted": {"23": 9},
        "winner": winner, "win_type": "all_fronts", "end_reason": "all_fights_resolved",
        "concurrent": {"valid": True, "fights": [{}, {}]}, "fight_replay_sha256": "e" * 64,
    }


def receipt(row):
    return {
        "eligible": True, "audit_status": "audited", "replay_sha256": row["fight_replay_sha256"],
        "qualified_fronts": len(row["concurrent"]["fights"]),
    }


class ConcurrentScoring(unittest.TestCase):
    def compare(self, left, right):
        with TemporaryDirectory() as tmp:
            path = Path(tmp)
            for name, row in (("baseline", left), ("candidate", right)):
                report = {
                    "mode": "duel", "opponent_mode": "self", "engine": "SC2_x64_Base75689",
                    "map": "AcropolisAIE.SC2Map", "rev_id": name, "scenarios": [row],
                }
                (path / name).write_text(json.dumps(report))
            [result] = summarize(path / "candidate", path / "baseline")
        return result

    def test_qualified_win_over_qualified_concurrent_draw_scores(self):
        baseline, candidate = game("Draw"), game()
        for row in (baseline, candidate):
            row["decision_training"] = receipt(row)
        row = self.compare(baseline, candidate)
        self.assertEqual(row["delta"], 0.5)
        self.assertEqual(row["result"], "win")

    def test_win_over_unchallenged_front_cannot_score(self):
        baseline, candidate = game("Draw"), game()
        baseline["decision_training"] = receipt(baseline)
        candidate["decision_training"] = {
            "eligible": False, "reasons": ["one_or_more_fronts_failed"],
            "fronts_failing_gate": [2],
        }
        row = self.compare(baseline, candidate)
        self.assertEqual(row["result"], "excluded")
        self.assertIsNone(row["delta"])
        self.assertIn("front order gate failed at 2", row["diagnostic"])

    def test_baseline_with_missing_qualification_leaves_no_delta(self):
        baseline, candidate = game("Draw"), game()
        candidate["decision_training"] = receipt(candidate)
        row = self.compare(baseline, candidate)
        self.assertEqual(row["baseline_result"], "excluded")
        self.assertIsNone(row["delta"])
        self.assertIn("requires a replay qualification", row["comparison"])

    def test_qualification_cannot_be_reused_for_a_different_replay(self):
        baseline, candidate = game("Draw"), game()
        baseline["decision_training"] = receipt(baseline)
        candidate["decision_training"] = receipt(candidate) | {"replay_sha256": "0" * 64}
        row = self.compare(baseline, candidate)
        self.assertIsNone(row["delta"])
        self.assertIn("does not bind the arena replay", row["diagnostic"])

    def test_single_front_scoring_remains_available(self):
        baseline, candidate = game("Draw"), game()
        for row, kind in ((baseline, "draw"), (candidate, "ko")):
            row.pop("concurrent")
            row.update(win_type=kind, end_reason="max_loops")
        self.assertEqual(self.compare(baseline, candidate)["delta"], 0.5)

    def test_portable_auditor_acceptance_supports_builtin_p1(self):
        self.assertTrue(controller_evidence(game())["live_pair_verified"])

    def test_missing_frozen_tool_excludes_only_concurrent_combat(self):
        concurrent = game()
        solo = game() | {"id": "solo", "scoring_mode": "non-combat"}
        result, manifest = {"scenarios": [concurrent, solo]}, {}
        with TemporaryDirectory() as tmp:
            folder = Path(tmp)
            qualify_combat_fronts(
                result, {"two-fronts": {"fights": [{}, {}]}, "solo": {}},
                folder / "tools" / "sc2-tactics-arena.py", folder / "arena.raw.json",
                folder / "catalog.json", manifest,
            )
        self.assertFalse(concurrent["decision_training"]["eligible"])
        self.assertNotIn("decision_training", solo)
        self.assertIn("decision_training_error", manifest)

    def test_fewer_recorded_fronts_than_planned_cannot_qualify(self):
        row = game()
        row["concurrent"]["fights"].pop()
        with TemporaryDirectory() as tmp:
            folder = Path(tmp)
            report, catalog = folder / "arena.json", folder / "catalog.json"
            report.write_text(json.dumps({"scenarios": [row]}))
            catalog.write_text(json.dumps({"scenarios": [{"id": row["id"], "fights": [{}, {}]}]}))
            result = qualify_batch(report, catalog)[row["id"]]
        self.assertFalse(result["eligible"])
        self.assertEqual(result["audit_status"], "missing_or_inconsistent_fronts")


if __name__ == "__main__":
    unittest.main()
