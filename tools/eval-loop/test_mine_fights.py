import importlib.util
import json
import math
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace as NS

from fight_report import (
    annotate_sources,
    compare,
    source_counts,
    summarize,
    swap_pairs,
    with_repeat,
)
from mine_fights import (
    contacts,
    exercises,
    isolated_raid,
    pursuits,
    raids,
    scenario,
    stack_recovery,
    swap_field,
)
from mix_drills import approach_drill, compose, isolated_drill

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
        tag=tag,
        unit_type=arena.UNIT_IDS[name],
        pos=NS(x=x, y=20),
        health=35,
        shield=0,
        weapon_cooldown=0,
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

    def test_advance_delay_is_local_and_measured_from_release(self):
        source = self.row["fights"][0]["source"]
        for delay in (-1, True, 1.5, self.row["max_loops"]):
            source["advance_after"] = delay
            with self.assertRaisesRegex(ValueError, "advance delay"):
                arena.parse_fights(self.row)
        source["advance_after"] = 5
        arena.parse_fights(self.row)

        def issued(tick):
            return [
                tags
                for _, tags, _, _ in self.trial.orders(
                    self.enemy, self.ours, tick, None
                )
            ]

        self.assertEqual(issued(104), [[4]])
        self.assertEqual(issued(108), [[3], [4]])
        self.assertEqual(issued(112), [[3], [4]])
        self.assertEqual(self.trial.rows[0]["advance_order"], 8)
        self.assertNotIn("advance_order", self.trial.rows[1])
        result = {
            "id": self.row["id"],
            "concurrent": self.trial.report(),
            "allow_macro": False,
            "opponent_mode": "dummy",
            "end_reason": "max_loops",
        }
        for front, damage in zip(
            result["concurrent"]["fights"], [None, 4], strict=True
        ):
            front.update(result="loss", reason="position conceded", first_damage=damage)
        rows = list(summarize([self.row], [result]))
        self.assertEqual([r["advance_order"] for r in rows], [8, None])
        self.assertEqual(
            [r["conceded_without_observed_damage"] for r in rows], [True, False]
        )

    def test_staggered_formations_keep_units_and_production(self):
        catalog = Path(__file__).with_name("production_fights.json")
        for base in json.loads(catalog.read_text())["scenarios"]:
            variant = approach_drill(base, 96)
            self.assertEqual(len(arena.parse_fights(variant)), 4)
            self.assertEqual(variant["home_production"], base["home_production"])
            self.assertNotEqual(variant["id"], approach_drill(base, 0)["id"])
            for old, new in zip(base["fights"], variant["fights"], strict=True):
                self.assertNotIn("advance_after", old["source"])
                self.assertEqual(new["source"]["advance_after"], 96)
                for key in ("p1_units", "p2_units"):
                    names = [name for name, n, *_ in old[key] for _ in range(n)]
                    self.assertEqual([r[0] for r in new[key]], names)
                    self.assertEqual(len({tuple(r[2:]) for r in new[key]}), len(names))
            with self.assertRaises(ValueError):
                approach_drill(base, base["max_loops"])
            base["fights"][0]["p1_units"][0][1] = 11
            with self.assertRaisesRegex(ValueError, "one to ten"):
                approach_drill(base, 0)

    def test_staggered_pro_contacts_retain_source_and_use_open_ground(self):
        variant = approach_drill(self.row, 24)
        parsed = arena.parse_fights(variant)
        for (src, ours, enemy), original in zip(parsed, self.fights, strict=True):
            self.assertEqual(src["key"], original["source"]["key"])
            self.assertEqual(src["formation"], "staggered")
            self.assertGreater(enemy[0][2] - ours[0][2], 12)
        self.fights[0]["source"]["objective"] = "protect_workers"
        with self.assertRaisesRegex(ValueError, "open fights"):
            approach_drill(self.row, 24)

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

    def test_recovery_requires_all_raiders_to_move_away(self):
        g = game()
        g["buildings"] = [[0, 1, "CommandCenter", 90, 20, 0, None, 17]]
        g["kills"].append([254, 1, "SCV", 90, 20, "Zergling", False])
        g["born"] = []
        g["positions"].extend(
            [
                [240, 2, "Zergling", 91, 20, 95],
                [480, 2, "Zergling", 117, 20, 92],
                [480, 2, "Zergling", 116, 20, 95],
            ]
        )
        key = self.fights[0]["source"]["key"]

        def mine(**changes):
            return list(raids({**g, **changes}, key, {}, recovery=True))

        (solo,) = mine()
        self.assertEqual(len(solo["fights"]), 1)
        source = solo["fights"][0]["source"]
        self.assertEqual(source["withdraw_after"], 120)
        self.assertEqual(source["next_loop"], 480)
        self.assertEqual(len(source["raider_positions"]), 2)
        (paired,) = raids(g, key, {("TvZ", key, 240, 1): self.fights}, recovery=True)
        self.assertEqual(paired["fights"], [*solo["fights"], self.fights[0]])
        self.assertFalse(mine(positions=g["positions"][:-1]))
        self.assertFalse(
            mine(positions=g["positions"] + [[480, 2, "Roach", 93, 20, 96]])
        )
        self.assertFalse(mine(born=[[360, 2, "Zergling", 91, 20, 92]]))
        self.assertFalse(mine(hall_moves=[[320, 1, 17, None, None]]))
        self.assertFalse(mine(buildings=[[0, 1, "CommandCenter", 90, 20, 0, 477, 17]]))
        groups = {}
        for i in range(6):
            other = dict(
                self.fights[0],
                p2_units=[["zergling", 2, 1, 0]],
                source=dict(
                    self.fights[0]["source"],
                    key=f"game{i}",
                    year=2024 if i == 4 else 2025,
                    patch="other" if i == 5 else source["patch"],
                ),
            )
            groups["TvZ", f"game{i}", 240, 1] = [other, other]
        (full,) = stack_recovery([solo, paired], groups, 5)
        self.assertEqual(
            {f["source"]["key"] for f in full["fights"]},
            {key, "game0", "game1", "game2", "game3"},
        )
        (small,) = stack_recovery([solo], groups, 3)
        self.assertEqual(full["fights"][:3], small["fights"])
        self.assertEqual(isolated_raid(full)["id"], solo["id"])
        self.assertEqual(len(arena.parse_fights(full)), 5)
        groups["TvZ", "cheap", 240, 1] = [
            dict(self.fights[0], source=dict(self.fights[0]["source"], key="cheap"))
        ]
        del groups["TvZ", "game0", 240, 1]
        self.assertFalse(list(stack_recovery([solo], groups, 5)))

    def test_raid_withdrawal_and_interrupted_recovery(self):
        from copy import deepcopy

        row = deepcopy(self.row)
        row.update(allow_macro=True, home_workers=True, max_loops=560)
        source = row["fights"][0]["source"]
        source.update(objective="protect_workers", withdraw_after=120)
        trial = arena.ConcurrentFights(
            NS(fights=arena.parse_fights(row), home_workers=True),
            [arena.ArenaSite("open", x, 20) for x in (41, 91)],
        )
        hall = NS(tag=55, unit_type=18, alliance=1, pos=NS(x=41, y=20))
        workers = [unit(i, "scv", 41) for i in range(10, 18)]
        for w in workers:
            w.alliance = 1
            w.orders = [NS(ability_id=3666)]
        trial.start(self.ours, self.enemy, 100, [hall, *workers])
        self.assertTrue(trial.report()["valid"])

        def orders(t):
            return list(trial.orders(self.enemy, self.ours, t, (150, 22)))

        self.assertEqual([r[0] for r in orders(216)], [23, 23])
        self.assertEqual(
            orders(220), [(16, [3], None, (150, 22)), (23, [4], 2, (91, 20))]
        )
        self.assertEqual(trial.macro["withdraw_order"], 120)
        workers[0].orders = []
        trial.observe_recovery(140, workers, self.enemy, 50)
        self.assertNotIn("clear_loop", trial.macro)
        self.enemy[0].pos.x = 65
        trial.observe_recovery(200, workers, self.enemy, 60)
        self.assertEqual(trial.macro["paused_at_clear"], 1)
        workers[0].orders = workers[1].orders
        trial.observe_recovery(216, workers, self.enemy, 70)
        self.assertEqual(trial.macro["resumed_end"], 1)
        self.assertEqual(trial.macro["first_resume"], 16)
        self.assertEqual(trial.macro["mined_after_clear"], 10)
        self.enemy[1].pos.x = 42
        trial.observe_recovery(240, workers, self.enemy, 75)
        self.assertNotIn("first_resume", trial.macro)
        trial.observe_recovery(260, workers, [], 80)
        self.assertEqual(trial.macro["clear_loop"], 260)
        self.assertEqual(trial.macro["paused_at_clear"], 0)
        self.assertEqual(trial.macro["mined_after_clear"], 0)
        source["withdraw_after"] = 0
        with self.assertRaises(ValueError):
            arena.parse_fights(row)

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

    def test_pursuit_uses_each_matching_contact_once(self):
        cases = [
            dict(
                self.fights[0],
                source=dict(self.fights[0]["source"], loop=t),
                p1_units=[["marine", 1, -1, 0], ["marauder", 1, -1, 1]],
                p2_units=[["roach", 2, 1, 0]],
            )
            for t in range(14)
        ]

        def mine(fs):
            return pursuits(
                {("TvZ", "test", 1, 1): fs}, "TvZ", "marine,marauder", "roach"
            )

        rows = mine(cases + self.fights)
        self.assertEqual([len(s["fights"]) for s in rows], [3, 3, 4, 4])
        self.assertEqual(len({s["id"] for s in rows}), 4)
        self.assertEqual(
            [src["loop"] for s in rows for src, *_ in arena.parse_fights(s)],
            list(range(14)),
        )
        self.assertNotIn("pull_wounded", cases[0]["source"])
        self.assertEqual(mine(cases[:1]), [])
        with self.assertRaises(ValueError):
            pursuits({}, "TvZ", "roach", "marine")

    def test_pursuit_pulls_only_one_wounded_opponent_per_site(self):
        sites = [
            dict(f, p1_units=[["marine", 2, -1, 0]], p2_units=[["roach", 2, 1, 0]])
            for f in self.fights
        ]
        row = pursuits({("TvZ", "test", 1, 1): sites}, "TvZ", "marine", "roach")[0]
        trial = arena.ConcurrentFights(
            NS(fights=arena.parse_fights(row), home_workers=False, allow_macro=False),
            [arena.ArenaSite("open", x, 20) for x in (41, 91)],
        )
        ours = self.ours + [unit(5, "marine", 40), unit(6, "marine", 90)]
        enemy = [unit(i, "roach", x) for i, x in enumerate((42, 42, 92, 92), 7)]
        for e in enemy:
            e.health_max = e.health
        trial.start(ours, enemy, 100)
        trial.observe(ours, enemy, NS(game_loop=100))
        self.assertEqual([o[0] for o in trial.orders(enemy, ours, 100, None)], [23, 23])
        enemy[0].health -= 1
        self.assertEqual(
            list(trial.orders(enemy, ours, 104, None)),
            [
                (16, [7], None, (51, 20)),
                (23, [8], 1, (41, 20)),
                (23, [9, 10], 2, (91, 20)),
            ],
        )
        enemy[1].health -= 2
        self.assertEqual(
            [o[0] for o in trial.orders(enemy[1:], ours, 108, None)], [23, 23]
        )
        self.assertEqual(trial.rows[0]["pull_order"], 4)
        self.assertNotIn("pull_order", trial.rows[1])
        report = {
            "id": row["id"],
            "concurrent": trial.report(),
            "allow_macro": False,
            "opponent_mode": "dummy",
            "end_reason": "max_loops",
        }
        self.assertEqual(
            [r["pull_order"] for r in summarize([row], [report])], [4, None]
        )
        row["fights"][0]["p2_units"][0][1] = 1
        with self.assertRaises(ValueError):
            arena.parse_fights(row)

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

    def test_damage_without_a_weapon_reset_and_after_concession(self):
        self.enemy[0].shield = 8
        self.trial.observe(self.ours, self.enemy, NS(game_loop=104))
        self.enemy[0].shield = 0
        self.enemy[0].health -= 3
        self.ours[0].pos.x = 90
        self.trial.observe(self.ours, self.enemy, NS(game_loop=108))
        self.enemy[0].health -= 7
        self.ours[0].health -= 4
        self.trial.observe(self.ours, self.enemy, NS(game_loop=112))
        self.trial.observe(self.ours, [], NS(game_loop=116))
        a, b = self.trial.rows
        self.assertEqual(a["reason"], "position conceded")
        self.assertEqual(a["ours_resets"], 0)
        self.assertEqual(a["enemy_first_hp_drop"], 8)
        self.assertEqual(a["enemy_hp_drop"], 11)
        self.assertEqual(a["enemy_late_hp_drop"], 7)
        self.assertEqual(a["ours_late_hp_drop"], 4)
        self.assertIsNone(a["ours_first_hp_drop"])
        self.assertEqual(b["ours_hp_drop"], 0)
        self.assertEqual(b["enemy_hp_drop"], 0)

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
                ability_id=23,
                WhichOneof=lambda _: "target_world_space_pos",
                target_world_space_pos=NS(x=41, y=20),
            ),
            108,
        )
        self.assertEqual([r["shared_orders"] for r in self.trial.rows], [1, 1])
        self.assertEqual([r["first_local_order"] for r in self.trial.rows], [8, None])

        self.assertEqual([r["distant_attack_moves"] for r in self.trial.rows], [0, 1])
        self.ours[1].weapon_cooldown = 10
        self.enemy[1].weapon_cooldown = 12
        self.trial.observe(self.ours, self.enemy, NS(game_loop=112))
        self.trial.observe(self.ours, self.enemy, NS(game_loop=116))
        self.ours[1].weapon_cooldown = 14
        self.trial.observe(self.ours, self.enemy, NS(game_loop=120))
        a, b = self.trial.rows
        self.assertEqual((a["ours_resets"], a["ours_first_reset"]), (0, None))
        self.assertEqual(
            (b["ours_resets"], b["ours_shooters"], b["ours_first_reset"]), (2, 1, 12)
        )
        self.assertEqual(b["enemy_resets"], 1)
        self.ours[1].pos.x = 45
        self.ours[1].weapon_cooldown = 20
        self.trial.observe(self.ours, self.enemy, NS(game_loop=124))
        self.assertEqual(b["ours_resets"], 2)
        self.assertEqual(a["ours_resets"], 0)

    def test_swapped_armies_keep_home_and_reverse_pro_perspective(self):
        from copy import deepcopy

        plan = deepcopy(self.row)
        plan.update(allow_macro=True, enemy_race="Terran")
        home, field = plan["fights"]
        home["source"]["objective"] = "protect_workers"
        field["p2_units"] = [["marauder", 2, 1.5, 0]]
        rev = swap_field(plan)
        self.assertEqual(rev["fights"][0], home)
        self.assertEqual(rev["fights"][1]["p1_units"], [["marauder", 2, -1.5, 0]])
        self.assertEqual(rev["fights"][1]["source"]["side"], 2)
        self.assertEqual(field["source"]["side"], 1)
        with self.assertRaises(ValueError):
            swap_field(dict(plan, enemy_race="Protoss"))

        def run(s):
            report = deepcopy(self.trial.report())
            report["macro"] = {
                "mining_start": 8,
                "original_workers_end": 7,
                "original_mining_end": 7,
                "workers_end": 8,
                "mining_end": 8,
                "mined": 100,
            }
            for row, f in zip(report["fights"], s["fights"], strict=True):
                row["source"] = f["source"]
            return {
                "id": s["id"],
                "concurrent": report,
                "revision": "same",
                "engine": "SC2",
                "effective_map": "m",
                "duel_seed": 5,
                "p1_start_xy": [10, 10],
                "race": "Terran",
                "enemy_race": "Terran",
                "applied_p1_upgrade_ids": [],
                "applied_p2_upgrade_ids": [],
                "allow_macro": True,
                "start_loop": 40,
                "end_loop": 600,
                "end_reason": "economy_window_complete",
                "opponent_mode": "dummy",
            }

        first, second = run(plan), run(rev)
        a, b = first["concurrent"]["fights"], second["concurrent"]["fights"]
        a[1]["positions"] = [[(48, 90, 20)], [(51, 92, 20), (51, 92, 21)]]
        b[1]["positions"] = [[(51, 90, 20), (51, 90, 21)], [(48, 92, 20)]]

        def pair():
            return list(swap_pairs([plan], [first], [second]))

        self.assertEqual(pair()[1]["excluded"], "")
        self.assertEqual(pair()[1]["swap_ours"], "2 marauder")
        for resource in ("minerals", "vespene"):
            target = f"p1_{resource}_target"
            actual = f"p1_fight_start_{resource}"
            first.update({target: 95, actual: 95})
            second.update({target: 95, actual: 100})
            self.assertEqual(pair()[0]["excluded"], actual)
            del second[actual]
            self.assertEqual(pair()[1]["excluded"], actual)
            second[actual] = 95
            self.assertEqual(pair()[0]["excluded"], "")
        b[1]["positions"][0].pop()
        self.assertEqual(pair()[0]["excluded"], "field rosters")
        b[0]["positions"] = []
        self.assertEqual(pair()[1]["excluded"], "combat positions")
        second["revision"] = "different"
        with self.assertRaises(ValueError):
            pair()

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
        home, distant = summarize([plan], [both])
        self.assertEqual(source_counts([home, distant, distant]), (2, 2))
        self.assertEqual(source_counts([home, dict(home, pro_side=2)]), (2, 1))
        self.assertEqual(distant["result"], report["fights"][1]["result"])
        both["end_reason"] = "sc2_game_ended"
        with self.assertRaises(ValueError):
            pair()
        both.update(end_loop=600, end_reason="economy_window_complete")
        plan["fights"][0]["source"]["withdraw_after"] = 120
        single["concurrent"]["fights"][0]["source"]["withdraw_after"] = 120
        with self.assertRaisesRegex(ValueError, "missing withdrawal"):
            pair()
        for run in (both, single):
            run["concurrent"]["macro"].update(
                withdraw_order=120,
                clear_loop=240,
                paused_at_clear=3,
                resumed_end=2,
                mined_after_clear=60,
            )
        self.assertEqual(pair()["prior_resumed_end"], 2)
        self.assertEqual(pair()["planned_withdrawal"], 120)
        single["concurrent"]["fights"][0]["positions"] = []
        self.assertEqual(pair()["excluded"], "combat positions")

    def test_open_field_checks_both_armies_and_halls(self):
        from mine_fights import open_field
        from situations import hall_sites

        g = game()
        site = self.fights[0]
        self.assertFalse(open_field(g, [], site))
        g["kills"] = g["kills"][:1]
        self.assertTrue(open_field(g, [], site))
        for owner, kind in ((1, "CommandCenter"), (2, "Hatchery")):
            g["buildings"] = [[0, owner, kind, 52, 20, 0, None, 17]]
            self.assertFalse(open_field(g, list(hall_sites(g)), site))
            g["buildings"][0][6] = 239
            self.assertTrue(open_field(g, list(hall_sites(g)), site))
        g["kills"].append([241, 2, "Drone", 42, 20, "Marine", False])
        self.assertFalse(open_field(g, [], site))

    def test_contact_boundary_uses_the_same_tick_and_one_hop_per_side(self):
        from mine_fights import nearby_omissions, open_field, position_samples

        g = game()
        g["kills"] = g["kills"][:1]
        g["positions"].extend(
            [
                [240, 1, "Marine", 51, 20, 51],  # on the boundary
                [240, 1, "Marine", 52, 20, 52],
                [240, 1, "Marine", 52, 20, 52],  # same tag
                [240, 1, "Marauder", 53, 20, 53],
                [240, 1, "Marine", 52, 23, 54],  # only close to omitted units
                [240, 2, "Roach", 52, 20, 55],  # close only to enemies
                [480, 1, "Marine", 52, 20, 56],
            ]
        )
        site, reverse = [f for _, f in contacts(g, "pro1")]
        samples = position_samples(g)
        missing = {"Marine": 1, "Marauder": 1}
        self.assertEqual(nearby_omissions(samples, site), {"our": missing, "enemy": {}})
        self.assertEqual(
            nearby_omissions(samples, reverse), {"our": {}, "enemy": missing}
        )
        self.assertFalse(open_field(g, [], site))
        self.assertFalse(open_field(g, [], reverse))
        site["p1_units"] = [["marine", 3, -1, 1], ["marauder", 1, -1, -1]]
        # The adjacent ranks are represented but the outside Roach can
        # shoot the Marine at x=51 without being near its own group.
        self.assertFalse(open_field(g, [], site))
        g["positions"] = [p for p in g["positions"] if p[-1] != 55]
        self.assertTrue(open_field(g, [], site))
        self.assertIsNone(nearby_omissions({}, site))
        site["source"]["objective"] = "protect_workers"
        self.assertIsNone(nearby_omissions(samples, site))

    def test_support_checks_targets_and_keeps_the_same_geometry_in_both_arms(self):
        from collections import Counter

        from mine_fights import open_field, outside_support, position_samples
        from support_drills import pairs, simultaneous

        g = game()
        g["upgrades"] = [
            [240, 1, "TerranInfantryWeaponsLevel1"],
            [241, 1, "Stimpack"],
            [219, 2, "ZergMeleeWeaponsLevel1"],
        ]
        g["positions"].extend(
            [
                [240, 1, "SiegeTankSieged", 55, 20, 10],
                [240, 1, "SiegeTankSieged", 55, 20, 10],
                [240, 1, "SiegeTankSieged", 56, 20, 11],
                [240, 1, "SiegeTank", 54, 20, 12],
                [480, 1, "SiegeTankSieged", 53, 20, 13],
            ]
        )
        src = self.fights[0]
        self.assertEqual(
            outside_support(position_samples(g), src), [(1, "SiegeTankSieged", 55, 20)]
        )
        self.assertFalse(open_field(g, [], src))
        stats = Counter()
        rows = list(pairs(g, "pro1", arena, stats))
        control, covered = rows
        self.assertEqual(stats["with_support"], 1)
        self.assertEqual(control["p1_upgrades"], ["TerranInfantryWeapons1"])
        self.assertEqual(covered["p2_upgrades"], ["ZergMeleeWeapons1"])
        self.assertEqual(covered["start_like"], control["id"])
        self.assertEqual(control["p2_units"], covered["p2_units"])
        self.assertEqual(control["p1_units"], covered["p1_units"][:-1])
        self.assertEqual(covered["p1_units"][-1][0], "siege-tank-sieged")
        self.assertEqual(covered["p1_units"][-1][2] - covered["p2_units"][0][2], 13)
        other = dict(self.fights[1], source=dict(self.fights[1]["source"], key="pro2"))
        other["p1_units"] = [["marine", 1, -2, 0]]
        other["p2_units"] = [["zergling", 2, 2, 0]]
        groups = {("TvZ", "pro2", 240, 1): [other]}
        a, b = simultaneous(rows, groups, 2, True, arena, stats)
        self.assertEqual(b["start_like"], a["id"])
        self.assertTrue(a["home_workers"])
        self.assertEqual(a["fights"][1:], b["fights"][1:])
        self.assertEqual(a["p1_upgrades"], b["p1_upgrades"])
        self.assertEqual(list(simultaneous(rows, groups, 3, True, arena, stats)), [])

    def test_ground_upgrade_families_are_sequential_and_match_the_tracker(self):
        from drill_comparison import UPGRADES

        for family, first in (
            ("TerranInfantryWeapons", 652),
            ("TerranInfantryArmors", 656),
            ("ProtossGroundWeapons", 1062),
            ("ProtossGroundArmors", 1065),
            ("ProtossShields", 1068),
            ("ZergMeleeWeapons", 1186),
            ("ZergGroundArmors", 1189),
            ("ZergMissileWeapons", 1192),
        ):
            names = arena.normalize_upgrades([family + "Level3", family + "2"])
            self.assertEqual(names, [family + str(i) for i in (1, 2, 3)])
            self.assertEqual(
                [arena.UPGRADE_SPECS[n][2] for n in names],
                list(range(first, first + 3)),
            )
            self.assertEqual(
                [UPGRADES[n] for n in names],
                [family + "Level" + str(i) for i in (1, 2, 3)],
            )

    def test_contact_audit_counts_both_perspectives_only_once(self):
        from io import StringIO
        from unittest.mock import patch
        from contact_audit import audit

        g = dict(game(), build=12345)
        g["positions"].append([480, 1, "Marine", 90, 20, 41])
        games = {"a": g, "b": dict(g, patch="5.0.16"), "c": dict(g, year=2024)}
        out = StringIO()
        with tempfile.TemporaryDirectory() as folder:
            index = Path(folder) / "players.json"
            index.write_text(json.dumps({"rows": [{"key": k} for k in "aabc"]}))
            with patch("contact_audit.load", side_effect=lambda _, k: games[k]), patch(
                "play_review.standard_start", return_value=True
            ):
                rows = audit(Path(folder), out, 2025)
        self.assertEqual(list(rows), [(2025, "5.0.14")])
        counts = rows[2025, "5.0.14"]
        self.assertEqual(counts["games"], 1)
        self.assertEqual(counts["contacts"], 2)
        self.assertEqual(counts["after_same_elsewhere"], 1)
        self.assertEqual(counts["after_other_local"], 1)
        self.assertEqual(counts["before"], 0)
        self.assertEqual(len(out.getvalue().splitlines()), 2)

    def test_tracker_continuity_rejects_recycled_and_changed_indices(self):
        from mine_fights import contact_history, position_samples

        g = game()
        g["positions"] += [
            [0, 1, "Marine", 40, 20, 41],
            [240, 1, "Marine", 40, 20, 43],
            [240, 1, "Marine", 40, 21, 44],
            [240, 1, "Marine", 41, 22, 45],
            [240, 1, "Marine", 40, 23, 46],
            [480, 1, "Marine", 40, 20, 41],
            [480, 1, "Marine", 53, 20, 43],
            [480, 1, "Marine", 40, 21, 44],
            [480, 2, "Marine", 41, 22, 45],
            [480, 1, "Marauder", 40, 23, 46],
            [480, 1, "Medivac", 42, 20, 47],
        ]
        g["born"] = [[240, 1, "Marine", 40, 20, 41], [480, 1, "Marine", 40, 21, 44]]
        site = {"source": {"loop": 240, "xy": [40, 20]}}
        history = contact_history(g, position_samples(g), site, 1)
        self.assertEqual(history["before"]["unmatched"], {"Marine": 5})
        self.assertEqual(history["after"], {
            "loop": 480,
            "same_local": {"Marine": 1},
            "same_elsewhere": {"Marine": 1},
            "unmatched": {"Marine": 3},
            "other_local": {"Marine": 1, "Marauder": 1, "Medivac": 1},
        })

    def test_source_audit_detects_missing_fighters_and_base_context(self):
        from unittest.mock import patch

        g = game()
        g["buildings"] = [
            [0, 1, "CommandCenter", 37, 24, 0, None, 17],
            [0, 2, "Hatchery", 45, 20, 242, None, 18],
        ]
        g["kills"].extend(
            [
                [251, 2, "Roach", 41, 21, "Marine", False],
                [361, 2, "Drone", 40, 20, "Marine", False],
            ]
        )
        row = {
            "exercise": self.row["id"],
            "site": 1,
            "source_replay": "pro1",
            "sample_loop": 240,
            "pro_side": 1,
            "pro_xy": [40, 20],
            "patch": g["patch"],
            "pro_map": g["map"],
            "objective": "hold",
        }
        g["positions"].extend(
            [
                [480, 1, "Marine", 52, 20, 41],
                [480, 2, "Zergling", 40, 20, 42],
                [240, 2, "Zergling", 50, 20, 200],
                [240, 2, "Roach", 53, 20, 201],
                [240, 1, "SiegeTankSieged", 54, 20, 202],
            ]
        )
        with patch("replay_archive.load", return_value=g):
            annotate_sources([row], [self.row], Path("archive"))
        self.assertIsNone(row["pro_our_before"])
        self.assertEqual(json.loads(row["pro_our_after"])["same_elsewhere"], {"Marine": 1})
        self.assertEqual(json.loads(row["pro_enemy_after"])["same_local"], {"Zergling": 1})
        self.assertTrue(row["pro_group_clipped"])
        self.assertEqual(
            json.loads(row["pro_our_outside_support"]), {"SiegeTankSieged": 1}
        )
        self.assertEqual(json.loads(row["pro_enemy_outside_support"]), {})
        self.assertEqual(json.loads(row["pro_our_omitted_neighbors"]), {})
        self.assertEqual(json.loads(row["pro_enemy_omitted_neighbors"]), {"Roach": 1})
        self.assertEqual(row["pro_our_hall_distance"], 5)
        self.assertIsNone(row["pro_enemy_hall_distance"])
        self.assertEqual(json.loads(row["pro_our_excess_deaths"]), {"Marine": 1})
        self.assertEqual(json.loads(row["pro_enemy_excess_deaths"]), {"Roach": 1})

    def original(self, name, **kwargs):
        return dict(
            self.fights[0],
            id=name,
            category="combat",
            our_race="Terran",
            enemy_race="Zerg",
            max_loops=kwargs.pop("max_loops", 560),
            **kwargs,
        )

    def test_mix_preserves_originals_and_avoids_repeated_games(self):
        drills = [self.original("a"), self.original("b")]
        groups = {("TvZ", "pro"): self.fights}
        rows, blocked = compose(arena, drills, groups, 3, 1, True)
        self.assertFalse(blocked)
        self.assertEqual(rows, compose(arena, drills, groups, 3, 1, True)[0])
        (row,) = rows
        self.assertTrue(row["home_workers"])
        self.assertEqual(
            [f["source"].get("drill_id") for f in row["fights"]], ["a", "b", None]
        )
        solo = isolated_drill(row)
        self.assertEqual(arena.parse_fights(solo), arena.parse_fights(row)[:1])
        self.assertEqual(solo["id"], row["id"] + "-alone")
        self.assertEqual(isolated_drill(dict(row, solo_id="opening"))["id"], "opening")
        self.assertTrue(solo["allow_macro"])
        third = isolated_drill(row, 3)
        self.assertEqual(third["id"], row["id"] + "-alone-3")
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "catalog.json"
            path.write_text(json.dumps([third, row]))
            control, full = arena.load_scenarios(path)
        self.assertEqual(control.placement_prefix, full.fights[:2])
        self.assertEqual(control.fights, full.fights[2:])
        self.assertEqual(full.placement_prefix, [])
        self.assertTrue(control.allow_macro)
        with self.assertRaises(ValueError):
            isolated_drill(row, 4)
        self.assertFalse(compose(arena, drills, groups, 4, 1)[0])
        (pair,) = compose(arena, drills, {}, 2, 1, picks=["b"])[0]
        self.assertEqual(pair["fights"][0]["source"]["drill_id"], "b")

    def test_pro_value_filter_keeps_archived_drill_and_requires_enough_sources(self):
        anchor = self.original("field")
        costly = dict(self.fights[0], p2_units=[["roach", 6, 2, 0]])
        close = dict(self.fights[1], p2_units=[["zergling", 3, 2, 0]])
        groups = {("TvZ", "pro"): [costly, close]}

        def pick(ratio):
            return compose(arena, [anchor], groups, 2, 1, pro_value_ratio=ratio)[0]

        self.assertFalse(pick(1.49))
        (row,) = pick(1.5)
        self.assertEqual(row["fights"][1], close)
        self.assertEqual(row["fights"][0]["p2_units"], anchor["p2_units"])
        self.assertFalse(compose(arena, [anchor], groups, 3, 1, pro_value_ratio=1.5)[0])
        for invalid in (0.9, float("nan"), float("inf")):
            with self.assertRaisesRegex(ValueError, "value ratio"):
                pick(invalid)

    def test_minimum_size_applies_to_each_pro_side_across_unit_types(self):
        anchor = self.original("field")
        full = dict(
            self.fights[0],
            p1_units=[["marine", 3, -2, 0]],
            p2_units=[["roach", 1, 2, 1], ["zergling", 2, 2, -1]],
        )

        def pick(fight, minimum):
            return compose(
                arena, [anchor], {("TvZ", "pro"): [fight]}, 2, 1, min_pro_units=minimum
            )[0]

        (row,) = pick(full, 3)
        self.assertEqual(row["fights"][0]["p1_units"], anchor["p1_units"])
        self.assertEqual(row["fights"][1], full)
        self.assertFalse(pick(dict(full, p1_units=[["marine", 2, -2, 0]]), 3))
        self.assertFalse(pick(dict(full, p2_units=[["roach", 2, 2, 0]]), 3))
        with self.assertRaisesRegex(ValueError, "minimum pro units"):
            pick(full, 0)

    def test_mineral_defense_with_legacy_and_pro_fights(self):
        miners = ["scv", 16, -3.2, 0.0]
        raid = self.original(
            "home",
            terrain="mineral-line-harass",
            use_main_base=True,
            scoring_mode="mineral-defense",
            p1_units=[miners, ["marine", 2, 3, 0]],
            p2_units=[["zergling", 6, 9.5, 0]],
            pass_net_econ_min=300,
        )
        drills = [raid, self.original("field")]
        groups = {("TvZ", "pro"): self.fights}
        (row,), blocked = compose(arena, drills, groups, 3, 1, home_defense=True)
        self.assertFalse(blocked)
        self.assertTrue(row["allow_macro"] and row["home_workers"])
        solo = isolated_drill(row)
        parsed = arena.parse_fights(row)
        self.assertEqual(arena.parse_fights(solo), parsed[:1])
        self.assertEqual(arena.home_worker_spawn(parsed, "Terran"), tuple(miners))
        self.assertEqual(len(raid["p1_units"]), 2)
        self.assertEqual(parsed[0][1], [("marine", 2, 3, 0)])
        self.assertEqual(parsed[0][2], [("zergling", 6, 9.5, 0)])
        self.assertEqual(parsed[1][0]["drill_id"], "field")
        self.assertIn("key", parsed[2][0])
        for picks in (["field"], ["home", "second"]):
            with self.assertRaisesRegex(ValueError, "pick one"):
                compose(
                    arena,
                    [*drills, dict(raid, id="second")],
                    groups,
                    3,
                    1,
                    picks=picks,
                    home_defense=True,
                )
        for extra in (
            {"p2_pre_cloaked": True},
            {"p2_loaded_transports": [{}]},
            {"p1_units": [["probe", 16, -3.2, 0]]},
        ):
            self.assertFalse(
                compose(
                    arena, [{**raid, **extra}, drills[1]], {}, 2, 1, home_defense=True
                )[0]
            )
        row["fights"][0]["source"]["worker_spawn"] = ["scv", 0, -3.2, 0]
        with self.assertRaisesRegex(ValueError, "worker spawn"):
            arena.parse_fights(row)

    def test_incompatible_drills_remain_separate(self):
        for changes in (
            {"p1_upgrades": ["Stim"]},
            {"p2_upgrades": ["Burrow"]},
            {"max_loops": 800},
            {"terrain": "ramp"},
            {"p1_energy": 150},
            {"scoring_mode": "escape"},
            {"p1_units": [["medivac", 1, 1, 0]]},
            {"p2_units": [["zergling", 1, 1, 0], ["creep-tumor-burrowed", 1, 1, 2]]},
        ):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                compose(
                    arena,
                    [self.original("a"), self.original("b", **changes)],
                    {},
                    2,
                    1,
                    picks=["a", "b"],
                )

    def test_shared_upgrades_are_explicit_and_preserved_in_control(self):
        drills = [
            self.original("a", p1_upgrades=["Stim"]),
            self.original("b", p2_upgrades=["Burrow"]),
        ]
        (row,) = compose(
            arena, drills, {}, 2, 1, picks=["a", "b"], share_upgrades=True
        )[0]
        self.assertEqual(row["p1_upgrades"], ["Stim"])
        self.assertEqual(row["p2_upgrades"], ["Burrow"])
        self.assertEqual(row["fights"][0]["source"]["extra_p2_upgrades"], ["Burrow"])
        self.assertEqual(row["fights"][1]["source"]["extra_p1_upgrades"], ["Stim"])
        self.assertEqual(isolated_drill(row)["p2_upgrades"], ["Burrow"])
        self.assertNotIn("p2_upgrades", drills[0])

    def test_mixed_control_tracks_local_abilities_and_support(self):
        units = self.fights[0]["p1_units"] + [["medivac", 1, 0, 1]]
        drills = [
            self.original("a", p1_units=units, expected_abilities=[3675]),
            self.original("b", expected_abilities=[3675], min_expected_casts=2),
        ]
        (row,) = compose(arena, drills, {}, 2, 1)[0]

        def run(spec):
            fs = arena.parse_fights(spec)
            trial = arena.ConcurrentFights(
                NS(fights=fs, home_workers=False, allow_macro=False),
                [arena.ArenaSite("open", x, 20) for x in (41, 91)[: len(fs)]],
            )
            ours = self.ours[: len(fs)] + [unit(9, "medivac", 41)]
            enemy = self.enemy[: len(fs)]
            trial.start(ours, enemy, 100)
            trial.observe(ours, enemy, NS(game_loop=100))
            cmd = NS(unit_tags=[1, 2], ability_id=3675, WhichOneof=lambda _: None)
            trial.command(cmd, 104)
            trial.observe(ours[1:], enemy, NS(game_loop=108))
            trial.command(
                NS(unit_tags=[1], ability_id=3675, WhichOneof=lambda _: None), 112
            )
            return {
                "id": spec["id"],
                "concurrent": trial.report(),
                "revision": "a",
                "engine": "SC2",
                "effective_map": "m",
                "duel_seed": 10,
                "p1_start_xy": [1, 2],
                "start_loop": 100,
                "race": "Terran",
                "enemy_race": "Zerg",
                "applied_p1_upgrade_ids": [],
                "applied_p2_upgrade_ids": [],
                "end_reason": "max_loops",
                "allow_macro": False,
                "opponent_mode": "dummy",
                "p1_upgrades": [],
                "p2_upgrades": [],
            }

        full = run(row)
        first, second = summarize([row], [full])
        self.assertEqual(source_counts([first, second]), (0, 0))
        self.assertEqual(first["our_support"], 1)
        self.assertEqual(first["result"], "loss")
        self.assertTrue(first["met_cast_count"])
        self.assertFalse(second["met_cast_count"])
        self.assertEqual(json.loads(first["accepted_abilities"]), {"3675": 1})
        self.assertEqual(json.loads(first["first_ability_loops"]), {"3675": 4})
        self.assertEqual(first["first_cast_minus_damage"], -4)
        self.assertIsNone(second["first_cast_minus_damage"])
        control = run(isolated_drill(row))
        later = isolated_drill(row, 2)
        single = dict(
            full,
            id=later["id"],
            concurrent={
                **full["concurrent"],
                "fights": full["concurrent"]["fights"][1:],
            },
        )
        (paired,) = compare([row], [single], [full], alone=True, alone_site=2)
        self.assertEqual(paired["site"], 2)
        self.assertFalse(paired["excluded"])
        self.assertEqual(paired["prior_result"], second["result"])
        (wrong,) = compare(
            [row], [dict(single, start_loop=104)], [full], alone=True, alone_site=2
        )
        self.assertEqual(wrong["excluded"], "start_loop")
        (matched,) = compare([row], [control], [full], alone=True)
        self.assertFalse(matched["excluded"])
        self.assertEqual(matched["prior_first_cast_loop"], 4)
        field = full["concurrent"]["fights"][0]
        field["first_ability_loops"]["3675"] = 12
        with self.assertRaisesRegex(ValueError, "invalid ability timing"):
            list(summarize([row], [full]))
        del field["first_ability_loops"]
        self.assertIsNone(next(summarize([row], [full]))["first_cast_loop"])
        with self.assertRaises(ValueError):
            list(summarize([row], [dict(full, p1_upgrades=["Stim"])]))

        macro = dict(row, allow_macro=True)
        played = dict(
            full,
            allow_macro=True,
            start_loop=100,
            end_loop=660,
            end_reason="economy_window_complete",
        )
        played["concurrent"]["macro"] = {
            "workers_start": 8,
            "workers_end": 8,
            "mining_end": 7,
            "mined": 185,
        }
        first, second = summarize([macro], [played])
        self.assertEqual(first["mined"], 185)
        self.assertIsNone(second["mined"])
        with self.assertRaises(ValueError):
            list(summarize([macro], [dict(played, end_loop=656)]))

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
