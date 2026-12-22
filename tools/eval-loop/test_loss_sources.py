import unittest
from collections import Counter

from loss_sources import loss_sources


class TestLossSources(unittest.TestCase):
    def test_twelve_lings_die_at_once_in_the_mine_drill(self):
        deaths = [
            [265 / 22.4, True, "Zergling", "WidowMineBurrowed", 78, 88, 0, 0, tag]
            for tag in range(12)
        ]
        deaths.append([13, False, "Marine", "Zergling"])
        s = loss_sources(deaths, [])["sources"]
        self.assertEqual(list(s), ["WidowMine"])
        self.assertEqual(s["WidowMine"]["units"], 12)
        self.assertEqual(s["WidowMine"]["value"], 300)
        self.assertEqual(s["WidowMine"]["early"], 300)

    def test_worker_building_and_morph_values_distinguish_the_leaders(self):
        deaths = [
            [5, True, "DroneBurrowed", "PhotonCannon"],
            [6, True, "Drone", "PhotonCannon"],
            [28, True, "Zergling", "SiegeTank"],
            [29, True, "Zergling", "SiegeTankSieged"],
            [30, True, "Hydralisk", "SiegeTankSieged"],
            [30, True, "Hatchery", "Zealot"],
            [31, True, "RavagerCocoon", "Zealot"],
        ]
        halls = [
            {"ours": False, "phase": "main", "tick": 4},
            {"ours": True, "phase": "unfinished", "tick": 88},
            {"ours": True, "phase": "expansion", "tick": 672},
        ]
        r = loss_sources(deaths, halls)
        self.assertAlmostEqual(r["first_base"], 30)
        s = r["sources"]
        self.assertEqual(s["PhotonCannon"]["workers"], 2)
        self.assertEqual(s["SiegeTank"]["units"], 3)
        self.assertEqual(s["SiegeTank"]["early"], 50)
        self.assertEqual(s["SiegeTank"]["peak"], 30)
        self.assertEqual(s["SiegeTank"]["peak_value"], 150)
        self.assertEqual(s["Zealot"]["value"], 550)
        self.assertEqual(s["Zealot"]["buildings"], 1)
        self.assertEqual(s["Zealot"]["early"], 0)

    def test_unknowns_and_summons_are_accounted_for(self):
        r = loss_sources(
            [
                [31, True, "SCV", "?"],
                [2, True, "SCV", None],
                [3, True, "Broodling", "Marine"],
                [4, True, "AutoTurret", "Marine"],
                [5, True, "Egg", "Marine"],
                [5, True, "FutureUnit", "Marine"],
            ],
            [],
        )
        self.assertEqual(r["excluded"], Counter(free=2, Egg=1, FutureUnit=1))
        self.assertEqual(list(r["sources"]), ["?"])
        self.assertEqual(r["sources"]["?"]["workers"], 2)
        self.assertEqual(r["sources"]["?"]["peak"], 0)
