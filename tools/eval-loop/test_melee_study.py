import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import patch

import melee_study as study


class MeleeStudyTests(unittest.TestCase):
    def setUp(self):
        self.spec = study.read(study.CATALOG)["scenarios"][0]
        self.row = {
            "id": self.spec["id"],
            "start_loop": 72,
            "end_loop": 520,
            "duel_seed": study.SEED,
            "p1_start_xy": study.SPAWN,
            "p1_start_types": {"drone": 12, "zergling": 32},
            "p1_end_types": {"drone": 7},
            "p2_start_types": {"reaper": 14},
            "p2_end_types": {"reaper": 8},
        }
        self.births = [(1, "Hatchery", 33, 138, 0)]
        for side, name, n in ((1, "Zergling", 32), (1, "Drone", 12), (2, "Reaper", 14)):
            self.births.extend((side, name, 30, i, -2) for i in range(n))

    def score(self):
        data = {"losses": Counter(Zergling=32, Drone=5), "kills": Counter(Reaper=6)}
        with (
            patch.object(study, "review", return_value=data),
            patch.object(study, "birth_positions", return_value=self.births),
        ):
            return study.score(Path("test.SC2Replay"), self.row, self.spec)

    def test_count_army_and_economy_even_on_pass(self):
        self.row["result"] = "win"
        self.assertEqual(self.score()["losses"], {"Zergling": 32, "Drone": 5})

    def test_mismatched_comparisons(self):
        for field, wrong in (
            ("duel_seed", 42),
            ("end_loop", 519),
            ("p1_start_xy", [5, 5]),
            ("p2_end_types", {"reaper": 7}),
            ("id", "wrong"),
        ):
            with (
                self.subTest(field=field),
                patch.dict(self.row, {field: wrong}),
                self.assertRaises(ValueError),
            ):
                self.score()

    def test_extra_wave(self):
        self.births.append((2, "Reaper", 33, 131, -2))
        with self.assertRaises(ValueError):
            self.score()
