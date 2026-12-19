import unittest
from collections import Counter

from drill_comparison import compare, contacts, perspective, roster
from spell_drills import check_spawn, probes


class DrillComparisonTests(unittest.TestCase):
    def setUp(self):
        self.game = {
            "year": 2025,
            "patch": "5.0.14",
            "build": 93333,
            "names": ["one", "two"],
            "map": "test",
            "bases": {"1": ["T", 1, 1], "2": ["Z", 90, 90]},
            "positions": [
                [240, 1, "Reaper", 42, 40, 10],
                [240, 2, "Zergling", 45, 42, 11],
                [240, 1, "Reaper", 80, 32, 12],
                [240, 2, "Zergling", 81, 32, 13],
            ],
            "kills": [
                [262, 2, "Zergling", 44, 40, "Reaper", False],
                [265, 2, "Zergling", 46, 40, "Reaper", False],
                [260, 1, "Reaper", 80, 30, "Zergling", False],
            ],
            "upgrades": [[242, 2, "zerglingmovementspeed"], [200, 1, "Stimpack"]],
            "buildings": [],
        }
        self.index = {
            "build": 93333,
            "events": [[250, 1, "KD8Charge", "KD8Charge", 45, 41]],
        }
        self.row = {
            "p1_units": [["reaper", 1, 0, 0]],
            "p2_units": [["zergling", 1, 0, 0]],
            "expected_abilities": [2588],
            "p2_upgrades": ["MetabolicBoost"],
        }

    def scenes(self, side=1):
        return [perspective(s, side) for s in contacts("pro1", self.game, self.index)]

    def test_parallel_and_research(self):
        scenes = self.scenes()
        self.assertEqual([s["parallel"] for s in scenes], [2, 2])
        self.assertEqual(scenes[1]["effects"], [])
        covered = set()
        match = compare(self.row, scenes, covered)
        self.assertEqual(
            (match["close_sites"], match["close_games"], len(covered)), (2, 1, 2)
        )
        self.assertEqual(match["effects"]["KD8Charge"]["observed"], 1)
        self.assertEqual(match["upgrades_supported"], 0)
        self.assertEqual(match["missing_upgrades"], ["p2 MetabolicBoost"])
        self.assertEqual(self.scenes(2)[0]["enemy"], {"reaper": 1})

    def test_effect_attribution_and_build(self):
        self.index["events"] = [
            [250, 2, "KD8Charge", "KD8Charge", 45, 41],
            [250, 0, "ForceField", "ForceField", 45, 41],
        ]
        self.row["expected_abilities"].append(1526)
        fx = compare(self.row, self.scenes(), set())["effects"]
        self.assertEqual(fx["KD8Charge"]["observed"], 0)
        self.assertEqual(fx["ForceField"]["neutral"], 1)
        self.assertEqual(fx["ForceField"]["observed"], 0)
        self.index["build"] = 10
        with self.assertRaises(ValueError):
            self.scenes()

    def test_missing_caster_rejects_high_overlap(self):
        self.row["p1_units"].append(["raven", 1, 0, 0])
        match = compare(self.row, self.scenes(), set())
        self.assertEqual(match["overlap_sites"], 2)
        self.assertEqual(match["close_sites"], 0)
        self.assertEqual(match["missing_our"], ["raven"])

    def test_raid_needs_worker_evidence(self):
        self.row.update(scoring_mode="worker-runby")
        self.row["p2_units"].append(["drone", 16, 0, 0])
        self.game["buildings"] = [[0, 2, "Hatchery", 45, 40, 0, None, 200]]
        self.assertEqual(compare(self.row, self.scenes(), set())["close_sites"], 0)
        self.game["kills"].append([255, 2, "Drone", 43, 41, "Reaper", False])
        result = compare(self.row, self.scenes(), set())
        self.assertEqual(result["close_sites"], 1)
        self.assertEqual(result["worker_loss_sites"], 1)

    def test_loaded_transport(self):
        row = {
            "p1_units": [],
            "p1_loaded_transports": [
                {"transport": "medivac", "cargo": [["widow-mine", 2]]}
            ],
        }
        self.assertEqual(roster(row, "p1"), {"medivac": 1, "widowmine": 2})

    def drills(self):
        return list(
            probes(
                self.game,
                "pro1",
                self.index,
                {"reaper": "reaper", "zergling": "zergling"},
                {"Stim": ("Terran",)},
            )
        )

    def test_spell_drill_is_before_effect_with_both_armies(self):
        (row,) = self.drills()
        self.assertEqual(row["p1_units"], [["reaper", 1, -2, 0]])
        self.assertEqual(row["p2_units"], [["zergling", 1, 1, 2]])
        self.assertEqual(row["p1_upgrades"], ["Stim"])
        self.assertEqual(row["expected_abilities"], [2588])
        self.index["events"][0][0] = 239
        self.assertFalse(self.drills())
        self.index["events"][0][0] = 250
        self.game["positions"].append([240, 2, "Queen", 47, 41, 31])
        self.assertFalse(self.drills())

    def test_trades_catch_missing_support_and_exclude_past_and_distant_kills(self):
        self.game["kills"].extend(
            [
                [232, 1, "Reaper", 43, 40, "Queen", False],
                [350, 2, "Roach", 43, 40, "SiegeTank", False],
                [360, 2, "Mutalisk", 43, 40, "Marine", False],
            ]
        )
        scene = self.scenes()[0]
        self.assertEqual(scene["after"]["absent"], [["SiegeTank"], ["Roach"]])
        self.assertEqual(scene["after"]["losses"], [{}, {"Zergling": 2, "Roach": 1}])
        self.assertEqual(
            compare(self.row, self.scenes(), set())["without_missing_actors"], 1
        )

    def test_spawn_validation(self):
        groups = [Counter(reaper=1), Counter(zergling=1)]
        self.assertEqual(check_spawn({"id": "x", **self.row}, {80: groups}), 80)
        for sample in ({80: groups, 90: groups}, {80: groups[::-1]}):
            with self.assertRaises(ValueError):
                check_spawn({"id": "x", **self.row}, sample)
