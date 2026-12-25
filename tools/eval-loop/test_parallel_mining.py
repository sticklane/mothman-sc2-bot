import unittest
from copy import deepcopy
from math import dist

from expansion_advisor import built_pool
from expansion_mining import deliveries
from parallel_mining import (
    LAYOUTS,
    RELIEF,
    ROSTERS,
    START,
    SUPPORT,
    check_targets,
    decision_window,
    follow_up,
    last_orders,
    line,
    model_sample,
    receiving_base,
    reinforcement,
    scenario,
)


class ParallelMiningTest(unittest.TestCase):
    def test_melee_and_mixed_keep_both_zergling_approaches(self):
        for layout in LAYOUTS:

            def enemies(attack, layout=layout):
                return [
                    u
                    for u in scenario(layout, "Terran", attack)["front"]
                    if not u["ally"]
                ]

            standard = enemies("screen")
            self.assertEqual(
                enemies("melee"), [u for u in standard if u["kind"] == 105]
            )
            self.assertEqual(
                enemies("mixed"),
                [u | {"count": 2} if u["kind"] == 9 else u for u in standard],
            )

    def test_distinct_attackers_and_correct_destinations(self):
        for layout in LAYOUTS:
            for race in ROSTERS:
                spec = scenario(layout, race, "screen")
                units, orders = [], []
                for wave in spec["front"]:
                    if wave["ally"]:
                        continue
                    x = spec["home"][0] + wave["dx"]
                    y = spec["home"][1] + wave["dy"]
                    point = min(
                        [spec["natural"], *spec["advance_points"]],
                        key=lambda p: dist(p, (x, y)),
                    )
                    for _ in range(wave["count"]):
                        tag = len(units) + 1
                        units.append([tag, True, wave["kind"], x, y])
                        orders.append([START + 4, tag, point])
                self.assertEqual(len(orders), 18)
                frame = {"units": units}
                check_targets(orders, spec, frame)
                for index, value in [(0, START + 8), (1, 2), (1, 99)]:
                    bad = deepcopy(orders)
                    bad[0][index] = value
                    with self.assertRaises(ValueError):
                        check_targets(bad, spec, frame)
                orders[0][2], orders[-1][2] = orders[-1][2], orders[0][2]
                with self.assertRaises(ValueError):
                    check_targets(orders, spec, frame)

    def test_hidden_attackers_and_commands_at_other_base(self):
        site = LAYOUTS["main"][2][0]
        units = [[1, False, 18, *site], [2, True, 9, *site]]
        units.extend([i, False, 45, *site] for i in range(3, 10))
        frame = {"units": units, "commands": [], "tick": START, "enemy_cells": [[2, 1]]}
        current = dict(
            frame,
            tick=START + 4,
            enemy_cells=[[2, 2]],
            commands=[{"code": 1, "tags": [3, 77], "ability": 16}],
            omissions=[{"tag": 4, "reason": "BudgetShort", "ability": 3666}],
        )
        trace = [{}] * (START // 4) + [frame, current]
        report, seen = line(trace, site, "Terran")
        self.assertEqual(seen, {START + 4})
        self.assertEqual(line(trace, site, "Terran", threat=105)[1], set())
        units[1][2] = 105
        self.assertEqual(line(trace, site, "Terran", threat=105)[1], {START + 4})
        units[1][2] = 9
        self.assertEqual(report["moves"], [[START + 4, 3]])
        self.assertEqual(report["budget_omissions"], [[START + 4, 4, 3666]])
        with self.assertRaisesRegex(ValueError, "simultaneous"):
            model_sample({"race": "Terran"}, {}, [frame, current], "main")

    def test_cover_preserves_raids_and_requires_new_units_at_each_hall(self):
        for layout, (_, _, sites) in LAYOUTS.items():
            for race, (kind, count) in RELIEF.items():
                screen = scenario(layout, race, "screen")
                relief = scenario(layout, race, "relief")
                self.assertEqual(relief["front"][:-2], screen["front"])
                self.assertEqual(relief["advance_points"], screen["advance_points"])
                for site in sites:
                    guards = [[tag, False, kind, *site] for tag in range(1, count + 1)]
                    frame = {
                        "tick": SUPPORT + 4,
                        "units": guards,
                        "commands": [{"code": 1, "tags": [1]}],
                    }
                    trace = [{}] * (SUPPORT // 4) + [{"units": []}, frame]
                    row = reinforcement(trace, site, race)
                    self.assertEqual(row["alive"], count)
                    self.assertEqual(row["first_order"], SUPPORT + 4)
                    trace[-2]["units"] = guards
                    with self.assertRaises(ValueError):
                        reinforcement(trace, site, race)

    def test_losses_on_decision_tick_are_already_observed(self):
        base = {"worker_deaths": [4, 8, 12]}
        candidate = {"first_change": 8, "worker_deaths": [12, 12]}
        frames = [{"tick": t, "units": []} for t in (4, 8, 12)]
        changed = deepcopy(frames)
        changed[1]["units"] = [[7, False, 45, 1, 1]]
        result = decision_window(base, candidate, frames, changed)
        self.assertFalse(result["units_matched_through_decision"])
        self.assertEqual(result["first_unit_difference"], 8)
        self.assertEqual(result["control"], {"already_lost": 2, "lost_after": 1})
        self.assertEqual(result["candidate"], {"already_lost": 0, "lost_after": 2})
        candidate["first_change"] = None
        self.assertNotIn("candidate", decision_window(base, candidate, frames, changed))
        with self.assertRaises(ValueError):
            decision_window(base, candidate, frames, changed[:-1])

    def test_take_only_the_last_sample_before_death(self):
        row = {"role": "miner", "tick": 332, "tag": 7, "death_tick": 600}
        game = {"samples": [row], "start": 332}
        samples = [
            {"tick": t, "workers": [[7, 0, 0, a]]}
            for t, a in [(592, 16), (596, 296), (600, 295)]
        ]
        last_orders(game, samples)
        self.assertEqual(row["last_ability"], 296)
        last_orders(game, samples[::2])
        self.assertIsNone(row["last_ability"])

    def test_only_arrivals_from_the_raided_sites_and_visible_pursuit(self):
        initial = {
            "tick": 328,
            "units": [[10, False, 45, 30, 0], [11, False, 45, 0, 0]],
        }
        end = {
            "tick": 332,
            "units": [
                [10, False, 45, 1, 0],
                [11, False, 45, 0, 0],
                [12, True, 105, 7, 0],
                [13, True, 9, 8, 0],
            ],
            "enemy_cells": [[12, 2], [13, 1]],
        }
        kills = [[333, 1, "SCV", 0, 0], [334, 2, "Drone", 0, 0], [335, 1, "SCV", 30, 0]]
        evidence = receiving_base(
            [{}] * 82 + [initial, end], [0, 0], 45, [[30, 0]], kills, 1
        )
        self.assertEqual(
            evidence,
            {
                "arrivals": {10: 332},
                "still_local": [10],
                "visible_raiders": {12: 332},
                "local_worker_kills": [333],
            },
        )

    def test_follow_up_counts_late_deaths_once(self):
        sample = {
            "tick": 332,
            "role": "miner",
            "death_tick": 573,
            "killer_initial_type": "Zergling",
        }
        game = {
            "case": "main-Terran-screen-usual",
            "start": 332,
            "samples": [
                sample,
                dict(sample, tick=424),
                dict(sample, death_tick=572),
                dict(sample, death_tick=None),
            ],
        }
        result = follow_up([game])["screen"]
        self.assertEqual(result["miners"], 3)
        self.assertEqual(result["deaths"], {90: 0, 240: 1, 540: 2})
        self.assertEqual(result["late_killers"], {"Zergling": 1})
        game["end"] = 1408
        sample["death_tick"] = 900
        self.assertEqual(
            follow_up([game])["screen"]["deaths"], {90: 0, 240: 1, 540: 1, 1076: 2}
        )

    def test_drone_only_consumed_at_new_foundation(self):
        build = {"code": 1, "ability": 1155, "tags": [7], "point": [4, 5]}
        pool = [9, False, 89, 4, 5]
        before = {"units": [[7, False, 104, 4, 5]], "commands": [build]}
        after = {"units": [pool], "commands": []}
        self.assertTrue(built_pool(7, {4: before, 8: after}))
        for wrong in ([9, True, 89, 4, 5], [9, False, 89, 5, 6], [9, False, 86, 4, 5]):
            self.assertFalse(built_pool(7, {4: before, 8: dict(after, units=[wrong])}))
        before["units"].append(pool)
        self.assertFalse(built_pool(7, {4: before, 8: after}))

    def test_return_abilities_require_loaded_worker_and_right_hall(self):
        def sample(tick, workers):
            return {"tick": tick, "halls": [[2, 0, 0]], "workers": workers}

        loaded = [
            [i, 2, 1, a, 2, [271]] for i, a in enumerate((296, 299, 1184, 3667), 1)
        ]
        loaded += [[5, 2, 1, 299, 3, [271]], [6, 2, 1, 299, 2, []]]
        frames = [
            sample(4, loaded),
            sample(8, [[i, 2, 1, 0, None, []] for i in range(1, 7)]),
        ]
        self.assertEqual(deliveries(frames, 2, [0, 0]), [(8, i) for i in range(1, 5)])
