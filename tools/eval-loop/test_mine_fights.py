import importlib.util
import json
import math
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace as NS

from fight_report import compare, summarize, with_repeat
from mine_fights import contacts, exercises, isolated_raid, raids, scenario

spec = importlib.util.spec_from_file_location(
    "simultaneous", Path(__file__).resolve().parents[1] / "sc2-tactics-arena.py"
)
arena = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = arena
spec.loader.exec_module(arena)


def game():
    return {
        "bases": {"1": ["T"], "2": ["Z"]},
        "names": ["A", "B"],
        "map": "Test",
        "patch": "5.0.14",
        "year": 2025,
        "positions": [
            [240, side, name, x + side, 20, x + side]
            for x in (40, 90)
            for side, name in ((1, "Marine"), (2, "Zergling"))
        ],
        "kills": [
            [when, 1, "Marine", x, 20, "Zergling", False]
            for when, x in ((241, 40), (245, 42), (299, 90))
        ],
    }


def unit(tag, name, x):
    return NS(
        tag=tag, unit_type=arena.UNIT_IDS[name], pos=NS(x=x, y=20), health=35, shield=0
    )


class ConcurrentTests(unittest.TestCase):
    def setUp(self):
        self.fights = [
            f for match, f in contacts(game(), "pro" + "1" * 64) if match == "TvZ"
        ]
        self.row = scenario("TvZ", self.fights, "observed")
        self.ours = [unit(1, "marine", 40), unit(2, "marine", 90)]
        self.enemy = [unit(3, "zergling", 42), unit(4, "zergling", 92)]
        self.trial = arena.ConcurrentFights(
            NS(
                fights=arena.parse_fights(self.row),
                home_workers=False,
                allow_macro=False,
            ),
            [arena.ArenaSite("open", x, 20) for x in (41, 91)],
        )
        self.trial.start(self.ours, self.enemy, 100)
        self.trial.observe(self.ours, self.enemy, NS(game_loop=100))

    def test_live_base_and_sampled_raider_required(self):
        g = game()
        g["buildings"] = [[0, 1, "CommandCenter", 90, 20, 0, None, 17]]
        g["kills"] += [[254, 1, "SCV", 90, 20, "Zergling", False]] * 2
        key = self.fights[0]["source"]["key"]
        groups = {("TvZ", key, 240, 1): self.fights}
        (row,) = raids(g, key, groups)
        home, field = row["fights"]
        self.assertEqual(home["source"]["victim"], "SCV")
        self.assertEqual(field["source"]["xy"], [40, 20])
        self.assertTrue(row["allow_macro"])
        self.assertEqual(isolated_raid(row)["fights"], [home])
        for change in (
            {"hall_moves": [[242, 1, 17, None, None]]},
            {"buildings": [[0, 1, "CommandCenter", 90, 20, 245, None, 17]]},
            {"buildings": [[0, 1, "CommandCenter", 90, 20, 0, 252, 17]]},
            {"positions": g["positions"][:-1]},
        ):
            self.assertFalse(list(raids({**g, **change}, key, groups)))

    def test_worker_raid_tracks_the_same_workers_after_evacuation(self):
        from copy import deepcopy

        row = deepcopy(self.row)
        row["allow_macro"] = True
        home = row["fights"][0]
        home["source"]["objective"] = "protect_workers"
        home["p1_units"] = []
        single = isolated_raid(row)
        spec = NS(
            fights=arena.parse_fights(single), home_workers=True, allow_macro=True
        )

        def worker(tag, x=41):
            w = unit(tag, "scv", x)
            w.alliance = 1
            w.orders = [NS(ability_id=3666)]
            return w

        workers = [worker(i) for i in range(10, 18)]

        hall = NS(tag=55, unit_type=18, alliance=1, pos=NS(x=41, y=20))

        def begin():
            trial = arena.ConcurrentFights(spec, [arena.ArenaSite("open", 41, 20)])
            trial.start([], self.enemy[:1], 100, [hall, *workers])
            return trial

        trial = begin()
        self.assertTrue(trial.report()["valid"])
        self.assertEqual(next(trial.attacks(self.enemy, workers[:1]))[1], 10)
        workers[0].orders = []
        self.assertFalse(begin().report()["valid"])
        obs = NS(
            game_loop=100,
            raw_data=NS(units=workers, event=NS(dead_units=[999])),
            score=NS(score_details=NS(collected_minerals=0)),
        )
        trial.observe([], self.enemy[:1], obs)
        obs.raw_data.units = [worker(i, 88) for i in range(11, 19)]
        obs.game_loop = 116
        trial.observe([], self.enemy[:1], obs)
        self.assertEqual(trial.rows[0]["result"], "unresolved")
        self.assertEqual(trial.macro["original_workers_end"], 7)
        self.assertEqual(trial.macro["workers_end"], 8)
        self.assertEqual(trial.macro["first_worker_missing"], 16)
        trial.observe([], [], obs)
        self.assertTrue(trial.report()["all_won"])
        defeat = trial.report("sc2_game_defeat")
        self.assertFalse(defeat["all_won"])
        self.assertEqual(defeat["fights"][0]["result"], "loss")
        self.assertTrue(trial.report()["all_won"])
        self.assertFalse(trial.macro["home_destroyed"])
        obs.raw_data.event.dead_units = [55]
        trial.observe([], [], obs)
        final = trial.report("economy_window_complete")
        self.assertFalse(final["all_won"])
        self.assertEqual(final["fights"][0]["reason"], "town hall destroyed")
        self.assertEqual(final["macro"]["home_loss_observed"], 16)
        with self.assertRaises(ValueError):
            arena.parse_fights(dict(single, allow_macro=False))
        with self.assertRaises(ValueError):
            arena.parse_fights(dict(row, fights=row["fights"][::-1]))

    def test_mine_both_perspectives_without_duplicate_sites(self):
        rows = list(contacts(game(), "pro1"))
        self.assertEqual([m for m, _ in rows], ["TvZ", "ZvT"] * 2)
        self.assertEqual(rows[1][1]["p1_units"][0][:2], ["zergling", 1])
        self.assertEqual([r["source"]["loop"] for r in self.fights], [240, 240])
        g = game()
        g["positions"][-1][0] = 480
        self.assertEqual(len(list(contacts(g, "pro2"))), 2)
        g["positions"][0][2] = "Unknown"
        self.assertFalse(list(contacts(g, "pro2")))

    def test_separate_teams_and_concession(self):
        self.assertEqual(
            list(self.trial.attacks(self.enemy, self.ours[:1])),
            [([3], 1, (41, 20)), ([4], None, (91, 20))],
        )
        self.ours[1].pos.x = 48
        self.trial.observe(self.ours, self.enemy[1:], NS(game_loop=116))
        report = self.trial.report()
        self.assertTrue(report["valid"])
        self.assertFalse(report["all_won"])
        self.assertEqual(report["peak_damage_fronts_22_loops"], 1)
        self.assertEqual([r["result"] for r in report["fights"]], ["win", "loss"])
        self.assertEqual(report["fights"][1]["reason"], "position conceded")
        self.trial.observe(self.ours, [], NS(game_loop=125))
        self.assertEqual(report["fights"][1]["result"], "loss")

    def test_partial_spawn_and_nonoverlapping_damage(self):
        self.ours[0].health -= 1
        self.trial.observe(self.ours, self.enemy, NS(game_loop=104))
        self.ours[1].health -= 1
        self.trial.observe(self.ours, self.enemy, NS(game_loop=128))
        self.assertEqual(self.trial.peak, 1)
        self.trial.observe(self.ours, [], NS(game_loop=132))
        self.assertEqual(self.trial.peak, 2)
        self.assertTrue(self.trial.report()["all_won"])
        broken = arena.ConcurrentFights(
            self.trial.spec, [arena.ArenaSite("open", x, 20) for x in (41, 91)]
        )
        broken.start(self.ours, [], 100)
        self.assertFalse(broken.report()["valid"])

    def test_shared_commands_are_not_local_targets(self):
        self.trial.command(
            NS(
                unit_tags=[1, 2],
                WhichOneof=lambda _: "target_world_space_pos",
                target_world_space_pos=NS(x=41, y=20),
            ),
            108,
        )
        self.assertEqual([r["shared_orders"] for r in self.trial.rows], [1, 1])
        self.assertEqual([r["first_local_order"] for r in self.trial.rows], [8, None])

    def test_mixed_sizes_and_macro_control(self):
        groups = {}
        for i in range(1, 6):
            f = dict(
                self.fights[0],
                p1_units=[["marine", 2, -1, 0]],
                p2_units=[["zergling", i, 1, 0]],
            )
            groups["TvZ", "k", 240 * i, 1] = [f]
        rows = exercises(groups)
        self.assertEqual(sorted(len(row["fights"]) for row in rows), [3, 3, 3, 4, 5])
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "catalog.json"
            path.write_text(json.dumps(rows))
            drills = arena.load_scenarios(path)
        self.assertEqual(arena.validate_scenarios(drills), [])
        self.assertTrue(all(map(arena._needs_isolated_batch, drills)))
        off, on = [d for d in drills if d.home_workers]
        self.assertEqual(off.fights, on.fights)
        self.assertFalse(off.allow_macro)
        self.assertTrue(on.allow_macro)
        for changes in (
            {"fights": self.fights * 3},
            {"p1_units": [1]},
            {"fights": [{}, {}]},
        ):
            with self.assertRaises(ValueError):
                arena.parse_fights(dict(self.row, **changes))

    def test_report_requires_complete_verified_exercises(self):
        game_row = {
            "id": self.row["id"],
            "concurrent": self.trial.report(),
            "end_reason": "max_loops",
            "allow_macro": False,
            "opponent_mode": "dummy",
        }
        result = list(summarize([self.row], [game_row]))
        self.assertEqual([s["source_replay"] for s in result], ["pro" + "1" * 64] * 2)
        for errors in ([], [game_row, game_row]):
            with self.assertRaises(ValueError):
                list(summarize([self.row], errors))
        with self.assertRaises(ValueError):
            list(summarize([self.row], [{**game_row, "end_reason": "timeout"}]))
        game_row["concurrent"]["valid"] = False
        with self.assertRaises(ValueError):
            list(summarize([self.row], [game_row]))

    def test_change_one_start_and_exclude_all_sites(self):
        from copy import deepcopy

        old = {
            "id": self.row["id"],
            "concurrent": self.trial.report(),
            "engine": "SC2",
            "revision": "a",
            "effective_map": "m",
            "duel_seed": 10,
            "p1_start_xy": [1, 2],
            "start_loop": 28,
            "race": "Terran",
            "enemy_race": "Zerg",
            "applied_p1_upgrade_ids": [],
            "applied_p2_upgrade_ids": [],
            "end_reason": "max_loops",
            "allow_macro": False,
            "opponent_mode": "dummy",
        }
        new = deepcopy(old)
        new["revision"] = "b"
        new["concurrent"]["fights"][1]["result"] = "win"

        def deltas(game):
            return [r["win_delta"] for r in compare([self.row], [old], [game])]

        again = deepcopy(old)
        again["concurrent"]["fights"][0]["result"] = "win"

        def repeated():
            return list(with_repeat([self.row], [old], [new], [again]))

        self.assertEqual([r["repeat_win_delta"] for r in repeated()], [1, 0])
        again["duel_seed"] += 1
        for row in repeated():
            self.assertEqual(row["excluded"], "repeat duel_seed")
            self.assertIsNone(row["win_delta"])
            self.assertIsNone(row["repeat_win_delta"])
        again["revision"] = "b"
        with self.assertRaises(ValueError):
            repeated()
        self.assertEqual(deltas(new), [0, 1])
        for field in (
            "duel_seed",
            "effective_map",
            "start_loop",
            "p1_start_xy",
            "engine",
        ):
            self.assertEqual(deltas({**new, field: None}), [None, None])
        new["concurrent"]["fights"][0]["positions"][0][0] = (1, 2, 3)
        self.assertEqual(deltas(new), [None, None])
        with self.assertRaises(ValueError):
            deltas({**new, "revision": None})

    def test_only_compare_the_same_raid_with_and_without_distant_combat(self):
        from copy import deepcopy

        plan = deepcopy(self.row)
        plan["allow_macro"] = True
        plan["fights"][0]["source"]["objective"] = "protect_workers"
        report = deepcopy(self.trial.report())
        report["fights"][0]["source"] = plan["fights"][0]["source"]
        report["macro"] = {
            "mining_start": 8,
            "original_workers_end": 4,
            "original_mining_end": 3,
            "mined": 100,
            "workers_end": 5,
            "mining_end": 4,
        }
        both = {
            "id": plan["id"],
            "revision": "one",
            "concurrent": report,
            "engine": "SC2",
            "effective_map": "m",
            "duel_seed": 42,
            "p1_start_xy": [1, 2],
            "race": "Terran",
            "enemy_race": "Zerg",
            "applied_p1_upgrade_ids": [],
            "applied_p2_upgrade_ids": [],
            "allow_macro": True,
            "start_loop": 40,
            "end_loop": 600,
            "end_reason": "economy_window_complete",
            "opponent_mode": "dummy",
        }
        single = deepcopy(both)
        single["id"] = isolated_raid(plan)["id"]
        single["concurrent"]["fights"].pop()
        single["concurrent"]["macro"]["original_workers_end"] = 5

        def pair():
            (row,) = compare([plan], [single], [both], alone=True)
            return row

        row = pair()
        self.assertEqual(row["excluded"], "")
        self.assertEqual(row["prior_original_workers_end"], 5)
        self.assertEqual(row["original_workers_end"], 4)
        for field, value in (("end_loop", 596), ("revision", "two")):
            old = single[field]
            single[field] = value
            with self.assertRaises(ValueError):
                pair()
            single[field] = old
        both.update(end_loop=556, end_reason="sc2_game_defeat")
        # A legacy report can still have an unresolved home objective.
        after = pair()
        self.assertEqual(after["result"], "loss")
        self.assertEqual(after["reason"], "sc2_game_defeat")
        self.assertEqual(after["economy_loops"], 516)
        self.assertEqual(after["prior_economy_loops"], 560)
        self.assertFalse(after["excluded"])
        _, distant = summarize([plan], [both])
        self.assertEqual(distant["result"], report["fights"][1]["result"])
        both["end_reason"] = "sc2_game_ended"
        with self.assertRaises(ValueError):
            pair()
        both.update(end_loop=600, end_reason="economy_window_complete")
        single["concurrent"]["fights"][0]["positions"] = []
        self.assertEqual(pair()["excluded"], "combat positions")

    def test_map_capacity(self):
        terrain = NS(
            w=160,
            h=160,
            near_start=lambda *a, **k: False,
            is_pathable=lambda *a, **k: True,
        )
        sites = arena.fight_sites(terrain, 5)
        self.assertTrue(
            all(
                math.hypot(a.cx - b.cx, a.cy - b.cy) >= 36
                for i, a in enumerate(sites)
                for b in sites[i + 1 :]
            )
        )
        terrain.w = terrain.h = 50
        with self.assertRaises(ValueError):
            arena.fight_sites(terrain, 2)
