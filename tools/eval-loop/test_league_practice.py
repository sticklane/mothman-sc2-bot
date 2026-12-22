import hashlib
import json
import tempfile
import unittest
from pathlib import Path

from league_practice import credit_league, displaced_start, register
from scheduler import LANES, choose


class PracticeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.runtime = Path(temp.name)
        self.folder = self.runtime / "checks/sweep"
        name = hashlib.sha256(b"one").hexdigest()[:16]
        self.case = self.folder / name
        self.case.mkdir(parents=True)
        self.plan = self.folder / "plan.json"
        self.plan.write_text(
            json.dumps(
                {
                    "fixtures": [
                        {
                            "id": "one",
                            "case": name,
                            "bots": ["Mothman", "A", "B"],
                            "seed": 8,
                            "map": "map",
                        }
                    ]
                }
            )
        )
        register(self.runtime, self.folder)
        self.state = {
            "jobs": {"target": {"finished": 10, "revision": "a"}},
            "drills_first": True,
            "revision": "a",
            "practice_seconds": 0,
        }
        self.game("Mothman", 5, 15)
        self.game("A", 18, 30)
        self.game("B", 20, 40)

    def game(self, bot, start, end, *, duration=None, **override):
        root = self.case / bot
        root.mkdir(exist_ok=True)
        meta = {
            "id": "one",
            "bot": bot,
            "state": "played",
            "exit": 0,
            "started": start,
            "finished": end,
            "reason": "ko",
            "winner": "Draw",
        }
        row = {
            "id": "one",
            "challenger": bot,
            "duel_seed": 8,
            "end_reason": "ko",
            "win_type": "draw",
            "winner": "Draw",
            "p1_start_xy": [12, 4],
            "arena_cx": 1,
            "arena_cy": 2,
            "p1_start_types": {"marine": 4},
            "p2_start_types": {"zealot": 2},
            "applied_p1_upgrade_ids": [],
            "applied_p2_upgrade_ids": [],
            "allow_macro": False,
            "macro_buildings_built": 0,
            "macro_workers_trained": 0,
            "p1_ability_accepted": {"23": 1},
            **override,
        }
        report = {
            "map": "map",
            "mode": "duel",
            "opponent_mode": "dummy",
            "engine": "SC2_x64_Base",
            "sc2_duel_wall_ms": 1000 * (duration or end - start),
            "scenarios": [row],
        }
        (root / "status.json").write_text(json.dumps(meta))
        (root / "arena.json").write_text(json.dumps(report))

    def check(self, seconds, now=45):
        credit_league(self.runtime, self.state, LANES["sc2"], now)
        self.assertEqual(self.state["practice_seconds"], seconds)

    def test_parallel_union_gaps_restart_and_cutoff(self):
        self.check(27)  # [10,15] + [18,40]
        self.state = json.loads(json.dumps(self.state))
        register(self.runtime, self.folder)
        self.check(27)
        self.assertEqual(self.state["league_practice"]["added"], 0)
        self.state["practice_seconds"] = 0
        self.state["jobs"]["external"] = {"finished": 70, "exit_code": 1}
        self.game("B", 50, 80)
        self.check(10, now=90)

    def test_remote_spawn_cannot_earn_practice_with_a_complete_roster(self):
        plan = {"id": "one", "p1_units": [["marine", 4, 4, 0]]}
        (self.case / "case.json").write_text(json.dumps({"scenarios": [plan]}))
        first = {"p1": [{"type": "marine", "x": 5, "y": 2} for _ in range(4)]}
        first["p1"][0]["x"] = 55
        self.game("Mothman", 5, 15, fight_snapshots={"start": first})
        self.check(0)
        first["p1"][0]["x"] = 6
        self.game("Mothman", 5, 15, fight_snapshots={"start": first})
        self.check(27)

    def test_archived_positions_use_the_right_side_and_layout(self):
        plan = {
            "id": "one",
            "p1_units": [["marine", 4, 4, 0]],
            "p2_units": [["marine", 1, 22, 0]],
        }
        first = {"p2": [{"type": "marine", "x": 27, "y": 2}]}
        row = {
            "id": "one",
            "arena_cx": 5,
            "arena_cy": 2,
            "fight_snapshots": {"start": first},
        }
        self.assertFalse(displaced_start(row, plan))
        first["p2"][0]["x"] = 9
        self.assertTrue(displaced_start(row, plan))
        self.assertFalse(displaced_start(row, dict(plan, use_main_base=True)))
        self.assertFalse(displaced_start(row, dict(plan, fights=[{}])))
        self.assertFalse(displaced_start(row, dict(plan, terrain="high-ground-ramp")))
        self.assertFalse(displaced_start(row, dict(plan, id="another")))
        self.assertFalse(
            displaced_start(dict(row, formation_check={"displaced": []}), plan)
        )

    def test_no_failed_or_unpaired_time(self):
        self.game("A", 18, 30, p1_start_xy=[2, 5])
        self.game("B", 20, 40, p1_ability_accepted={})
        self.check(0)
        self.game("A", 18, 30, win_type="invalid_setup")
        self.game("B", 20, 40, duel_seed=7)
        self.check(0)
        self.game("Mothman", 5, 15, p1_ability_accepted={})
        self.game("B", 20, 40)
        self.check(0)

    def test_active_job_future_and_timing(self):
        self.state["active"] = {"sc2": {"lane": "target"}}
        self.check(0)
        self.state["active"].clear()
        self.game("A", 18, 30, duration=10)
        self.check(13, now=35)  # [10,15] + [20,28], B is not finished
        self.check(25)

    def test_manifest_pinned_and_fail_closed(self):
        self.plan.write_text(self.plan.read_text() + " ")
        self.check(0)
        self.assertIn("manifest changed", self.state["league_error"])
        register(self.runtime, self.folder)
        (self.case / "B/status.json").write_text("{")
        self.check(0)
        self.assertIn("league_error", self.state)
        self.game("B", 20, 40)
        self.check(27)
        self.assertNotIn("league_error", self.state)

    def test_drill_floor_and_target_still_apply(self):
        self.state.update(practice_batches=4, practice_seconds=86400 - 28)
        self.check(86399)
        self.assertEqual(choose("sc2", self.state, 100), "drill")
        self.state["practice_seconds"] += 1
        self.assertEqual(choose("sc2", self.state, 100), "screen")
        self.state["revision"] = "b"
        self.assertEqual(choose("sc2", self.state, 100), "target")
