import json
import sqlite3
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from wall_drills import extract, mine, prompt, report, score, tiles
from wall_passage_drill import depot_passage, planned_wall


def game(*rows):
    return {
        "bases": {"1": ["P", 15, 15], "2": ["Z", 105, 105]},
        "buildings": list(rows),
        "kills": [],
        "upgrades": [],
        "positions": [],
        "end": 6000,
        "patch": "test",
        "map": "training",
        "names": ["one", "two"],
    }


def cases(g, task):
    return [d for d in extract(g) if d["task"] == task]


class WallDrillsTest(unittest.TestCase):
    def test_planned_wall_checks_spawn_orientation_and_stages_each_slot(self):
        wall = {
            "passage": [[18.5, 10.5], [12.5, 10.5]],
            "supply": [[15, 10], [15, 12]],
            "production": [[15.5, 7.5]],
            "gap": None,
        }
        hall = [1, False, 18, 8.5, 10.5]
        receipt = {
            "race": "Terran",
            "stats": {"wall": wall},
            "study": {"frames": [{}, {"units": [hall, [2, True, 18, 30, 30]]}]},
        }
        case = planned_wall(receipt)
        self.assertEqual(case["home"], (8.5, 10.5))
        self.assertEqual(case["marcher"], (105, 18.5, 10.5))
        self.assertEqual(
            case["buildings"], [(47, 15, 10), (47, 15, 12), (21, 15.5, 7.5)]
        )
        self.assertIsNone(case["guard"])
        wall["passage"].reverse()
        with self.assertRaisesRegex(ValueError, "inward"):
            planned_wall(receipt)
        wall["passage"].reverse()
        receipt["race"] = "Protoss"
        hall[2] = 59
        with self.assertRaisesRegex(ValueError, "incomplete"):
            planned_wall(receipt)
        wall.update(gap=[15.5, 10.5], supply=[[17, 6]])
        guard = planned_wall(receipt)
        self.assertEqual(guard["guard"], (73, 15.5, 10.5))
        self.assertEqual(guard["buildings"], [(60, 17, 6), (62, 15.5, 7.5)])
        self.assertEqual(guard["goal"], [12.5, 10.5])

    def test_depot_passage_requires_approach_both_sides_of_gap_and_exit(self):
        gap = (133.0, 50.0)
        crossing = [
            (68, (131.7, 50.4)),
            (72, (132.4, 50.5)),
            (80, (133.5, 50.7)),
            (88, (134.6, 50.8)),
        ]
        self.assertEqual(
            depot_passage(crossing, gap), {"entered": 72, "crossed": 80, "exited": 88}
        )
        self.assertIsNone(depot_passage(crossing[1:], gap))
        self.assertIsNone(depot_passage(crossing[:-1], gap))
        bypass = crossing[:2] + [(76, (132.8, 51.3)), (80, (133.5, 51.3)), crossing[-1]]
        self.assertIsNone(depot_passage(bypass, gap))

    def test_order_uses_only_earlier_starts_and_separates_outcomes(self):
        pylon = [100, 1, "Pylon", 30, 30, 300, None]
        gateway = [400, 1, "Gateway", 33, 31, 900, None]
        g = game(pylon, gateway, [500, 2, "Hatchery", 90, 90, 900, None])
        g["kills"] = [
            [399, 1, "Probe", 32, 31],
            [400, 2, "Zergling", 33, 30],
            [500, 1, "Probe", 60, 50],
        ]
        case = cases(g, "order")[1]
        self.assertEqual(prompt(case)["prefix"], [pylon[:5]])
        self.assertNotIn("reference", prompt(case))
        self.assertNotIn("outcome", prompt(case))
        self.assertEqual(case["outcome"]["before"]["workers_lost"], 1)
        self.assertEqual(case["outcome"]["after"]["workers_lost"], 0)
        self.assertEqual(case["outcome"]["after"]["enemy_losses"], 1)
        self.assertFalse(
            score(case, dict(case["reference"], kind="Forge"))["same_kind"]
        )
        g["buildings"].append([400, 1, "Assimilator", 17, 12, 700, None])
        self.assertEqual(len(cases(g, "order")), 2)

    def test_wall_needs_face_contacts_and_clear_tiles(self):
        self.assertEqual(tiles("Pylon", 4, 5), {(3, 4), (3, 5), (4, 4), (4, 5)})
        self.assertIn((6, 6), tiles("Gateway", 5, 5))
        g = game(
            [100, 1, "Pylon", 10, 10, 500, None],
            [600, 1, "Gateway", 12, 10, 900, None],
            [800, 1, "Gateway", 15, 10, 1300, None],
        )
        (case,) = cases(g, "wall")
        action = case["reference"]
        self.assertTrue(score(case, action)["joins_wall"])
        self.assertFalse(score(case, dict(action, x=14))["clear_of_prior_sites"])
        self.assertFalse(score(case, dict(action, x=16))["joins_wall"])
        self.assertTrue(score(case, dict(action, y=11))["joins_wall"])
        g["upgrades"] = [[780, 1, "Barracks → BarracksFlying"]]
        self.assertEqual(cases(g, "wall"), [])

    def test_guard_uses_contemporaneous_observations(self):
        g = game(
            [100, 1, "Gateway", 132, 135, 1948, None],
            [1556, 1, "Gateway", 136, 135, 2596, None],
        )
        g["positions"] = [[2640, 1, "Probe", 134, 135], [2639, 2, "Zergling", 136, 130]]
        self.assertEqual(cases(g, "guard"), [])
        g["positions"][1][0] = 2640
        (case,) = cases(g, "guard")
        self.assertNotIn("target", prompt(case))
        self.assertEqual(case["threats"], [["Zergling", 136, 130]])
        self.assertTrue(score(case, case["reference"])["occupied"])
        self.assertFalse(score(case, dict(case["reference"], tick=2641))["occupied"])
        g["buildings"][1][6] = 2640
        self.assertEqual(cases(g, "guard"), [])

    def test_battery_needs_full_open_gap_and_temporary_occupancy(self):
        g = game(
            [400, 1, "Pylon", 111, 137, 810, None],
            [900, 1, "Gateway", 111, 132, 1870, None],
            [4889, 1, "ShieldBattery", 111, 135, None, 5288],
        )
        g["positions"] = [[5280, 2, "Hellion", 114, 138], [5288, 2, "Reaper", 115, 140]]
        (case,) = cases(g, "battery")
        action = case["reference"]
        self.assertEqual(case["outcome"]["contacts"], g["positions"][:1])
        self.assertEqual(score(case, action)["covered_loops"], 399)
        self.assertEqual(score(case, dict(action, tick=4989))["covered_loops"], 299)
        self.assertEqual(score(case, dict(action, x=112))["covered_loops"], 0)
        self.assertEqual(score(case, None)["reference_loops"], 399)
        with self.assertRaises(ValueError):
            score(case, dict(action, until=4889))
        g["buildings"][1][3] += 1
        self.assertEqual(cases(g, "battery"), [])
        g["buildings"][1][3] -= 1
        g["buildings"][2][5] = 5040
        self.assertEqual(cases(g, "battery"), [])

    def test_block_uses_actual_later_site_and_counts_omissions(self):
        g = game(
            [100, 1, "Pylon", 100, 98, 500, 1000],
            [1100, 2, "Hatchery", 100, 100, 2500, None],
        )
        (case,) = cases(g, "block")
        self.assertEqual(len(prompt(case)["target"]), 25)
        self.assertEqual(score(case, case["reference"])["covered_loops"], 900)
        self.assertEqual(score(case, dict(case["reference"], y=97))["covered_loops"], 0)
        self.assertEqual(case["outcome"]["hall_start"], 1100)
        case.update(year=2026, patch="test", build=1)
        with self.assertRaises(ValueError):
            report({"a": case}, {})
        counted = report({"a": case}, {"a": None})["groups"][
            "2026 / test / 1 / PvZ / block"
        ]
        self.assertEqual(counted["omitted"], 1)
        self.assertEqual(counted["reference_loops"], 900)
        g["buildings"][1][0] = 999
        self.assertEqual(cases(g, "block"), [])

    def test_training_archive_excludes_validation_and_older_builds(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "decisions").mkdir()
            db = sqlite3.connect(root / "decisions/decisions.sqlite")
            try:
                db.executescript("""
                create table games(sha,source,split,error);
                create table game_builds(sha,year,baseBuild);
                insert into games values ('a','pro','train',''),('b','pro','validation',''),('c','pro','train',''),('d','loop','train','');
                insert into game_builds values ('a',2025,1),('b',2026,2),('c',2023,3),('d',2025,4);
                """)
            finally:
                db.close()
            data = game(
                [0, 1, "Nexus", 15, 15, 0, None], [100, 1, "Pylon", 10, 10, 500, None]
            )
            (root / "a.js").write_text('storeGame("a",' + json.dumps(data) + ")")
            (case,) = mine(root)
            self.assertEqual((case["sha"], case["year"], case["build"]), ("a", 2025, 1))
