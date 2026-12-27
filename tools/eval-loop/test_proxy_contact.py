import unittest
from pathlib import Path
from unittest.mock import patch

from proxy_contact import CASES, cannon_exposure, review, scenario


def unit(tag, kind, x, vitality, *, enemy=False):
    return [tag, enemy, kind, x, 0, vitality, 0, None]


class ProxyContactTests(unittest.TestCase):
    def test_frozen_foundations_and_builder_placements(self):
        self.assertEqual(
            CASES, ("stack", "pair", "lone", "triple", "early", "late", "near", "far")
        )
        times = {
            "stack": [1984, 2016, 2792, 3064],
            "pair": [1984, 2016],
            "lone": [1984],
            "triple": [1984, 2016, 2792],
            "early": [1984, 2016, 2472, 2744],
            "late": [1984, 2016, 2952, 3224],
            "near": [1984, 2016, 2672, 2944],
            "far": [1984, 2016, 2872, 3144],
        }
        positions = [(95, 173), (98, 170), (94, 170), (96, 169)]
        for case, ticks in times.items():
            with self.subTest(case=case):
                spec = scenario(case)
                self.assertEqual(spec["home"], [72.5, 171.5])
                self.assertEqual(spec["natural"], [97, 170])
                self.assertEqual(spec["waves"], [])
                self.assertFalse(spec["focus"])
                self.assertEqual(
                    [(r["kind"], r["tick"], r["dx"], r["dy"]) for r in spec["front"]],
                    [(60, 1192, 25.5, 1.5), (60, 1224, 23.5, -0.5), (63, 1952, 29, 4)]
                    + [
                        (84, t - 4, x - 74, y - 171.5)
                        for t, (x, y) in zip(
                            ticks, positions[: len(ticks)], strict=True
                        )
                    ],
                )
                self.assertTrue(
                    all(not r["ally"] and r["count"] == 1 for r in spec["front"])
                )
                self.assertEqual(
                    spec["warp"],
                    [
                        [t, x, y]
                        for t, (x, y) in zip(
                            ticks, positions[: len(ticks)], strict=True
                        )
                    ],
                )
        with self.assertRaises(ValueError):
            scenario("rear")

    def test_exposure_uses_visible_cells_and_observed_vitality(self):
        cannon = unit(1, 66, 10, 235, enemy=True)
        other = unit(2, 66, 12, 190, enemy=True)
        zealot = unit(3, 73, 3, 150)
        ally = unit(4, 66, 8, 300)
        damaged = unit(3, 73, 4, 130)
        frames = [
            {"tick": 0},
            {"tick": 4, "units": [cannon, zealot], "enemy_cells": [(1, 1)]},
            {
                "tick": 8,
                "units": [cannon, zealot, ally, other],
                "enemy_cells": [(1, 2)],
            },
            {
                "tick": 12,
                "units": [cannon, other, damaged],
                "enemy_cells": [(1, 2), (2, 2)],
            },
        ]
        report = cannon_exposure(frames)
        self.assertEqual(
            report["first_visible"],
            [
                {
                    "tick": 8,
                    "site": [10, 0],
                    "vitality": 235,
                    "nearest_zealot": {
                        "tag": 3,
                        "point": [3, 0],
                        "vitality": 150,
                        "distance": 7,
                    },
                },
                {
                    "tick": 12,
                    "site": [12, 0],
                    "vitality": 190,
                    "nearest_zealot": {
                        "tag": 3,
                        "point": [4, 0],
                        "vitality": 130,
                        "distance": 8,
                    },
                },
            ],
        )
        self.assertEqual(
            report["first_damage_with_visible_cannon"],
            {
                "tick": 12,
                "zealots": [{"tag": 3, "point": [4, 0], "before": 150, "after": 130}],
                "visible_cannons": 2,
            },
        )

    def test_terminal_review_counts_survivors_and_real_clearance(self):
        host = {
            "player_id": 1,
            "result": "Victory",
            "checkpoints": [{"tick": 3200, "workers": 18}],
            "rush": {"exit": None},
            "stats": {"charged_events": 12},
            "shadow": {"first_difference": {"tick": 2700}},
        }
        game = {
            "end": 3200,
            "buildings": [[1996, 2, "PhotonCannon", 95, 173, 2636, 3120]],
            "kills": [
                [3000, 1, "Zealot"],
                [3120, 2, "PhotonCannon"],
                [3160, 2, "Probe"],
            ],
            "born": [[2200, 1, "Zealot"], [2250, 1, "Zealot"]],
        }
        frames = [
            {
                "tick": 3200,
                "units": [unit(1, 73, 12, 120), unit(2, 73, 30, 50, enemy=True)],
            }
        ]
        guest = {"warp_orders": [[1984, 55, 95, 173]]}
        with patch(
            "proxy_contact.checked_front", return_value=(host, game, frames, guest)
        ) as checked:
            report = review(Path("lone.json"), 4200, {})
        self.assertTrue(checked.call_args.kwargs["allow_terminal"])
        self.assertEqual(report["result"], "Victory")
        self.assertEqual(report["sites_cleared"], 1)
        self.assertEqual(report["all_sites_cleared_tick"], 3120)
        self.assertEqual(report["trained_zealots_surviving"], 1)
        self.assertEqual(
            report["workers"],
            {"lost": 0, "killed": 1, "ours_at_end": 18, "ours_observed_at_end": 0},
        )
        self.assertEqual(report["first"], 2700)
        self.assertEqual(report["casualties"], game["kills"])
        self.assertIsNone(report["launch_tick"])


if __name__ == "__main__":
    unittest.main()
