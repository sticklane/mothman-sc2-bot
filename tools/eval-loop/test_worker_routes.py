import unittest
from copy import deepcopy

from mine_defense import compare, scenarios
from worker_routes import recovery, reinforcement_timing


def unit(tag, name, x, *, cargo=False, enemy=False, order=(), cloak=3):
    return [
        (1 << 32) + tag,
        int(enemy),
        name,
        x,
        0,
        name == "Nexus",
        False,
        True,
        40,
        40,
        cloak,
        False,
        0,
        None,
        [order] if order else [],
        cargo,
    ]


class RouteTests(unittest.TestCase):
    def setUp(self):
        self.setup = {
            "main": {"xy": [0, 0], "workers": 1},
            "natural": {"xy": [25, 0], "workers": 1},
        }
        self.stats = {k: {"workers_lost": 0} for k in self.setup}
        self.frames = {
            4 * i: [
                unit(1, "Probe", x, cargo=i in (3, 5), order=[298, 0]),
                unit(2, "Probe", 26, cargo=i == 1),
                unit(3, "Nexus", 25),
                unit(4, "Marine", 8, enemy=True),
            ]
            for i, x in enumerate([0, 2, 5, 18, 22, 18, 22])
        }

    def score(self):
        return recovery(self.frames, 4, 24, self.setup, self.stats)

    def test_first_move_is_observed_per_worker(self):
        self.frames[4][0][14].append([16, 0])  # queued behind Gather
        self.frames[8][0][14] = [[16, 0]]
        self.frames[12][0][14] = [[16, 0]]
        routes = self.score()["routes"]
        self.assertEqual(routes[1]["first_move"], 8)
        self.assertIsNone(routes[2]["first_move"])

    def test_departure_and_two_returns_follow_the_same_tag(self):
        result = self.score()
        self.assertEqual(result["arrived"], 1)
        self.assertEqual(result["repeated"], 1)
        self.assertEqual(result["resident_returns"], 0)
        route = result["routes"][1]
        self.assertEqual(route["deliveries"], [16, 24])
        self.assertEqual(route["arrival"], 12)
        points = route["encounter"]["leadup"]
        self.assertEqual(points[-2][:6], [4, "Marine", 8, 0, 2, 0])
        self.assertEqual(points[-1][:6], [0, "Marine", 8, 0, 5, 0])
        self.assertEqual(route["encounter"]["distance"], 3)
        self.assertEqual(route["encounter"]["enemy"], 4)
        self.assertEqual(route["encounter"]["evidence"], "near")

    def test_damage_or_closest_approach_outside_the_near_cutoff(self):
        for frame in self.frames.values():
            frame[3][3] = -4
        route = self.score()["routes"][1]
        self.assertEqual(route["encounter"]["evidence"], "closest")
        self.assertEqual(route["encounter"]["distance"], 6)
        self.assertIsNone(route["first_damage"])
        self.frames[8][0][8] -= 6
        route = self.score()["routes"][1]
        self.assertEqual(route["first_damage"], 8)
        self.assertEqual(route["encounter"]["evidence"], "HP drop")
        self.assertEqual(route["encounter"]["distance"], 9)

    def test_targeted_order_before_proximity_and_hidden_enemy(self):
        self.frames[4][0][14] = [[23, 2**32 + 4]]
        self.assertEqual(self.score()["routes"][1]["encounter"]["evidence"], "targeted")
        self.frames[4][3][10] = 1
        pair = self.score()["routes"][1]["encounter"]
        self.assertEqual(pair["tick"], 8)
        self.assertEqual(pair["leadup"][-2][1:4], [None, None, None])

    def test_carried_in_minerals_or_lifted_hall_do_not_count(self):
        self.frames[8][0][15] = True
        self.frames[24][2][6] = True
        self.assertEqual(self.score()["delivered"], 0)

    def test_missing_workers_or_cargo_are_not_evidence(self):
        del self.frames[24][0]
        with self.assertRaisesRegex(ValueError, "survivors"):
            self.score()
        self.stats["main"]["workers_lost"] = 1
        self.assertEqual(self.score()["delivered"], 0)
        self.frames[12][0].pop()
        with self.assertRaisesRegex(ValueError, "cargo"):
            self.score()
        del self.frames[4][1]
        with self.assertRaisesRegex(ValueError, "cohorts"):
            self.score()

    def test_reinforcement_rosters(self):
        for supply in (2, 4, 6):
            for spec in scenarios(shelter=True, support=supply):
                _, (kind, count, *_) = spec["p1_natural_units"]
                self.assertEqual(count * (1 if kind == "marine" else 2), supply)
        with self.assertRaises(ValueError):
            list(scenarios(support=2))

    def test_defender_fires_before_arrival_and_ignores_enemy_marine(self):
        setup = deepcopy(self.setup)
        setup["natural"]["defenders"] = 1
        line = {"first_guard_reset_loop": 4, "guard_cooldown_resets": 1}
        row = {"start_loop": 4, "two_base_setup": setup, "two_base": {"natural": line}}
        index = {
            "units": {
                1: [1, 2, "Marine", 25, 0, 15, []],
                2: [2, 2, "Marine", 20, 0, None, []],
                3: [1, 2, "SCV", 1, 0, 7, []],
                4: [1, 2, "SCV", 1, 0, 8, []],
            }
        }
        frames = {
            t: [
                unit(1, "Marine", 25 - t * 1.2),
                unit(2, "Marine", 20, enemy=True, cloak=1 if t == 4 else 3),
            ]
            for t in (4, 8, 12)
        }

        def score():
            return reinforcement_timing(frames, row, "marine", 1, index, 16)

        v = score()
        self.assertEqual(v["arrivals"], {1: 8})
        self.assertEqual(v["first_natural_threat"], 4)
        self.assertEqual(v["workers_lost_before_fire"], 1)
        self.assertEqual(v["lost"], 1)
        line["first_guard_reset_loop"] = None
        with self.assertRaisesRegex(ValueError, "firing"):
            score()
        line["guard_cooldown_resets"] = 0
        self.assertIsNone(score()["workers_lost_before_fire"])
        index["units"][1][0] = 2
        with self.assertRaisesRegex(ValueError, "reinforcements"):
            score()

    def test_generation_and_comparison(self):
        variants = list(scenarios(shelter=True, marines=9))
        self.assertEqual(len(variants), 3)
        for s in variants:
            self.assertEqual(s["p1_natural_units"][0][1], 8)
            self.assertEqual(s["p2_units"][1][1], 9)
        with self.assertRaises(ValueError):
            list(scenarios(shelter=True, paired_mining=True))
        row = {
            "map": "m",
            "build": 1,
            "base": [0, 0],
            "spawns": [],
            "duration": 36,
            "shelter_setup": self.setup,
        }
        other = deepcopy(row)
        other["shelter_setup"]["main"]["miners"] = []
        self.assertEqual(compare(row, other), {"shelter_setup": True})
