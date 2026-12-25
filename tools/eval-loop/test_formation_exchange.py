import unittest
from copy import deepcopy

from formation_exchange import by_source, exchange, observe


class ExchangeTest(unittest.TestCase):
    def setUp(self):
        self.front = {
            "orders": [[4, 23, [1, 2], 99, False]],
            "samples": [
                [4, [[1, 0, 0, 45, 0, None], [2, 1, 0, 45, 0, None]], []],
                [8, [[1, 0, 0, 25, 8, None], [2, 1, 0, 45, 8, None]], []],
                [12, [[1, 0, 0, 20, 4, None], [2, 1, 0, 45, 4, None]], []],
            ],
            "death_ticks": {},
        }

    def test_isolate_changed_actor_and_measure_same_tick_across_sites(self):
        other = deepcopy(self.front)
        other["orders"] = [[4, 23, [2], 99, False], [4, 16, [1], [-1, 0], False]]
        other["samples"][1][1][0][4] = 0
        other["samples"][2][1].pop(0)
        other["death_ticks"] = {"1": 12}
        later = deepcopy(self.front)
        later["orders"].append([8, 23, [2], 100, False])
        trace = exchange([self.front] * 3, [other, later, other], 8)
        self.assertEqual(trace["tick"], 4)
        self.assertEqual([s["site"] for s in trace["sites"]], [1, 3])
        first = trace["sites"][0]
        self.assertEqual([actor["tag"] for actor in first["actors"]], [1])
        self.assertEqual(
            first["defend"], {"cooldown_rises": 1, "deaths": 0, "hp_change": -25}
        )
        self.assertEqual(
            first["policy"], {"cooldown_rises": 0, "deaths": 1, "hp_change": -45}
        )

    def test_visibility_gap_and_short_horizon_are_unknown(self):
        self.front["samples"][1][1].pop(0)
        self.assertIsNone(observe(self.front, {1}, 4, 12))
        self.assertIsNone(observe(self.front, {2}, 4, 16))

    def test_group_order_only_and_queued_replacements(self):
        other = deepcopy(self.front)
        self.assertIsNone(exchange([self.front], [other], 8))
        other["orders"] = [[4, 23, [2], 99, False], [4, 23, [1], 99, False]]
        self.assertEqual(exchange([self.front], [other], 8)["sites"][0]["actors"], [])
        other["orders"][0][-1] = True
        self.assertEqual(
            exchange([self.front], [other], 8)["sites"][0]["actors"][0]["tag"], 2
        )

    def test_repeated_formations_count_as_one_replay(self):
        summary = by_source(
            [
                {"key": "a", "trade": -25},
                {"key": "a", "trade": 125},
                {"key": "b", "trade": 0},
            ]
        )
        self.assertEqual(len(summary), 2)
        self.assertEqual(
            summary["a"], {"pairs": 2, "mean": 50, "minimum": -25, "maximum": 125}
        )
