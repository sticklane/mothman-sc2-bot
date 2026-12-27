import unittest

from air_pursuit import CASES, measure, scenario
from front_drill import losses


def unit(tag, enemy, kind, x, y, life):
    return [tag, enemy, kind, x, y, life, 0, None]


def order(ability, target, tags, code=1):
    return {"ability": ability, "target": target, "tags": tags, "code": code}


class AirPursuitTest(unittest.TestCase):
    def test_torches_case_specs(self):
        city = [
            (3240, 60, 1, -9.5, -108.5),
            (3240, 62, 1, -11.0, -105.0),
            (3240, 67, 1, -6.0, -105.0),
            (3240, 72, 1, -14.0, -107.0),
            (3240, 1910, 1, -8.5, -102.5),
        ]
        expected = {
            "cross": [(4596, 496, 1, -6.0, -107.6)],
            "early": [(4468, 496, 1, -6.0, -107.6)],
            "late": [(4724, 496, 1, -6.0, -107.6)],
            "double": [(4596, 496, 1, -6.0, -107.6), (4948, 496, 1, -8.5, -94.5)],
            "cross-right": [(4596, 496, 1, -6.0, -107.6)],
            "release": [(5264, 496, 1, -6.0, -107.6), (5616, 496, 1, -8.5, -94.5)],
            "still": [(4596, 496, 1, -6.0, -107.6)],
            "stalkers": [(4596, 74, 3, -7.5, -103.5)],
            "static": [(4596, 74, 3, -7.5, -103.5)],
            "ground": [(4300, 73, 3, -14.5, -103.5)],
        }
        self.assertEqual(set(CASES), expected.keys())
        for case, waves in expected.items():
            with self.subTest(case=case):
                middle = [] if case == "ground" else [(3700, 73, 3, -9.5, -104.5)]
                front = [
                    {"tick": t, "kind": k, "count": n, "dx": x, "dy": y, "ally": False}
                    for t, k, n, x, y in city + middle + waves
                ]
                goals = {"ground": [128, 74], "cross-right": [145, 68]}
                self.assertEqual(
                    scenario(case),
                    {
                        "home": [124.5, 159.5],
                        "natural": goals.get(case, [108, 74]),
                        "waves": [],
                        "front": front,
                        "focus": False,
                        "kite": case not in ("ground", "still", "static"),
                    },
                )

    def test_explicit_orders_and_sampled_life_by_tempest(self):
        marine = unit(1, False, 48, 0, 0, 45)
        reaper = unit(2, False, 49, 0, 0, 60)
        other_marine = unit(3, False, 48, 3, 0, 45)
        air = unit(10, True, 496, 3, 4, 300)
        other_air = unit(11, True, 496, 3, 7, 300)
        hurt_air = unit(10, True, 496, 3, 4, 293)
        frames = [
            {"tick": 0, "commands": []},
            {
                "tick": 4,
                "units": [marine, reaper, air],
                "commands": [order(23, 10, [1], 2), order(16, 10, [1])],
            },
            {
                "tick": 8,
                "units": [marine, reaper, other_marine, hurt_air, other_air],
                "commands": [
                    order(23, None, [1]),
                    order(23, 10, [1, 1, 2, 3]),
                    order(3674, 11, [3]),
                ],
            },
            {
                "tick": 12,
                "units": [marine, air],
                "commands": [order(23, 10, [1])],
            },
        ]
        result = measure(frames)
        self.assertEqual(result["distinct_marine_recipients"], 2)
        self.assertEqual(
            result["first_tempest_target"],
            {"tick": 8, "target": 10, "recipient_distances": [[1, 5.0], [3, 4.0]]},
        )
        air, other = result["tempests"]
        self.assertEqual(air["samples"], 3)
        self.assertEqual(air["changes"], [[4, 300], [8, 293], [12, 300]])
        self.assertEqual(air["min_health_plus_shield"], 293)
        self.assertEqual(air["distinct_recipients"], 2)
        self.assertEqual(len(air["targeting_orders"]), 2)
        self.assertEqual(other["distinct_recipients"], 1)
        self.assertEqual(other["last_observed_tick"], 8)

    def test_losses_include_both_sides_and_known_structures(self):
        kills = [
            (8, 2, "Marine", 0, 0, "Tempest", False),
            (9, 1, "Stargate", 0, 0, "Marine", False),
            (10, 1, "Hatchery", 0, 0, "Marine", True),
            (11, 1, "Drone", 0, 0, "Marine", False),
        ]
        self.assertEqual(
            losses(kills, 2),
            {
                "own": {"units": {"Marine": 1}, "structures": {}},
                "enemy": {
                    "units": {"Drone": 1},
                    "structures": {"Hatchery": 1, "Stargate": 1},
                },
            },
        )
