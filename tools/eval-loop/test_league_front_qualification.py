import csv
import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from league_practice import credit_league, register
from league_report import report


class LeagueFrontQualification(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.runtime = Path(tmp.name)
        self.league = self.runtime / "checks" / "league"
        case = hashlib.sha256(b"scenario").hexdigest()[:16]
        self.fixture = self.league / case
        self.fixture.mkdir(parents=True)
        self.scoreboard = self.runtime / "scoreboard"
        self.scoreboard.mkdir()
        plan = {
            "fixtures": [
                {"id": "scenario", "case": case, "bots": ["Mothman", "Candidate"], "seed": 3, "map": "map"},
            ],
        }
        (self.league / "plan.json").write_text(json.dumps(plan))
        self.setup_fronts([{}, {}])
        register(self.runtime, self.league)
        self.state = {"jobs": {}, "practice_seconds": 0}

    def setup_fronts(self, fronts):
        (self.fixture / "case.json").write_text(json.dumps({"scenarios": [{"id": "scenario", "fights": fronts}]}))

    def duel(self, bot, first, last, *, failing=(), setup_valid=None, **override):
        replay = "a" * 64 if bot == "Mothman" else "b" * 64
        training = {
            "eligible": not failing, "audit_status": "audited", "replay_sha256": replay,
            "qualified_fronts": 2 - len(failing), "fronts_failing_gate": list(failing),
            "fronts": [
                {
                    "status": "excluded" if site in failing else "qualified",
                    "sides": [
                        {"side": 1, "tactical_orders": 5},
                        {"side": 2, "tactical_orders": 0 if site in failing else 3},
                    ],
                }
                for site in (1, 2)
            ],
        }
        row = {
            "id": "scenario", "challenger": bot, "end_reason": "all_fights_resolved",
            "winner": "Mothman-P2" if bot == "Mothman" else "Mothman-P1",
            "win_type": "all_fronts", "scoring_mode": "combat", "duel_seed": 3,
            "concurrent": {"valid": True, "fights": [{"orders": 5}, {"orders": 5}]},
            "decision_training": training, "fight_replay_sha256": replay,
            "rival_accepted": 8, "rival_sha256": "c" * 64, "p2_bot": "Rival",
            "p1_ability_accepted": {"23": 10}, "p1_lost_val": 20, "p2_lost_val": 35,
            "p1_start_xy": [6, 7], "arena_cx": 3, "arena_cy": 4, "category": "regression",
            "p1_start_types": {"marine": 4}, "p2_start_types": {"zealot": 2},
            "applied_p1_upgrade_ids": [], "applied_p2_upgrade_ids": [],
            "allow_macro": False, "macro_buildings_built": 0, "macro_workers_trained": 0,
            "start_loop": 16, "end_loop": 116,
        } | override
        if setup_valid is not None:
            row["two_base_valid"] = setup_valid
            row.pop("concurrent")
            row.pop("decision_training")
            row["win_type"] = "econ_pass" if bot == "Candidate" else "econ_fail"
        directory = self.fixture / bot
        directory.mkdir(exist_ok=True)
        arena = {
            "map": "map", "opponent_mode": "self", "mode": "duel", "engine": "SC2_x64_Base",
            "sc2_duel_wall_ms": 1000 * (last - first), "scenarios": [row],
            "decision_auditor_sha256": "d" * 64,
        }
        receipt = {
            "id": row["id"], "bot": bot, "state": "played", "exit": 0,
            "started": first, "finished": last, "reason": row["end_reason"], "winner": row["winner"],
        }
        (directory / "arena.json").write_text(json.dumps(arena))
        (directory / "status.json").write_text(json.dumps(receipt))
        return directory

    def score(self):
        self.assertEqual(report([self.league], self.scoreboard, {}, "test"), 2)
        with (self.scoreboard / "pairs.csv").open() as file:
            [pair] = csv.DictReader(file)
        return pair

    def credit(self):
        credit_league(self.runtime, self.state, ["target", "drill"], 50)
        self.assertNotIn("league_error", self.state)
        return self.state["practice_seconds"]

    def test_inactive_rival_front_blocks_score_and_elapsed_credit(self):
        self.duel("Mothman", 10, 20)
        self.duel("Candidate", 25, 35, failing=(2,))
        pair = self.score()
        self.assertEqual(pair["status"], "front order gate failed at 2")
        self.assertEqual(pair["verdict_delta"], "")
        self.assertEqual(pair["trade_delta"], "")
        self.assertEqual(self.credit(), 0)
        with (self.scoreboard / "fronts.csv").open() as file:
            [front] = [r for r in csv.DictReader(file) if r["bot"] == "Candidate" and r["site"] == "1"]
        self.assertEqual(front["qualification"], "excluded")
        self.assertEqual(front["p1_tactical_orders"], "5")
        self.assertEqual(front["p2_tactical_orders"], "0")

    def test_qualified_pair_scores_and_credits_time_once(self):
        self.duel("Mothman", 10, 20)
        self.duel("Candidate", 25, 35)
        pair = self.score()
        self.assertEqual(pair["status"], "paired")
        self.assertEqual(pair["verdict_delta"], "2")
        self.assertEqual(self.credit(), 20)
        self.assertEqual(self.credit(), 20)
        self.assertEqual(self.state["league_practice"]["added"], 0)

    def test_explicit_planned_fronts_require_replay_evidence(self):
        self.duel("Mothman", 10, 20)
        candidate = self.duel("Candidate", 25, 35)
        path = candidate / "arena.json"
        data = json.loads(path.read_bytes())
        data["scenarios"][0].pop("concurrent")
        data["scenarios"][0].pop("decision_training")
        path.write_text(json.dumps(data))
        self.assertEqual(self.score()["status"], "missing front qualification")
        self.assertEqual(self.credit(), 0)

    def test_wrong_replay_receipt_blocks_both_consumers(self):
        self.duel("Mothman", 10, 20)
        self.duel("Candidate", 25, 35, fight_replay_sha256="f" * 64)
        self.assertEqual(self.score()["status"], "unverified front qualification")
        self.assertEqual(self.credit(), 0)

    def test_different_qualification_tool_blocks_both_consumers(self):
        self.duel("Mothman", 10, 20)
        candidate = self.duel("Candidate", 25, 35)
        path = candidate / "arena.json"
        data = json.loads(path.read_bytes())
        data["decision_auditor_sha256"] = "e" * 64
        path.write_text(json.dumps(data))
        self.assertEqual(self.score()["status"], "different front qualification tools")
        self.assertEqual(self.credit(), 0)

    def test_invalid_dedicated_two_base_arm_gets_no_score_or_credit(self):
        self.setup_fronts([])
        self.duel("Mothman", 10, 20, setup_valid=False, scoring_mode="mineral-defense")
        self.duel("Candidate", 25, 35, setup_valid=True, scoring_mode="mineral-defense")
        self.assertEqual(self.score()["status"], "control incomplete")
        self.assertEqual(self.credit(), 0)


if __name__ == "__main__":
    unittest.main()
