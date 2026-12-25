import unittest
from copy import deepcopy
from math import dist

from expansion_advisor import built_pool
from expansion_mining import deliveries
from parallel_mining import (
    LAYOUTS,
    ROSTERS,
    START,
    check_targets,
    follow_up,
    line,
    model_sample,
    scenario,
)


class ParallelMiningTest(unittest.TestCase):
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
        self.assertEqual(report["moves"], [[START + 4, 3]])
        self.assertEqual(report["budget_omissions"], [[START + 4, 4, 3666]])
        with self.assertRaisesRegex(ValueError, "simultaneous"):
            model_sample({"race": "Terran"}, {}, [frame, current], "main")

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
