import unittest
from unittest.mock import patch

from gas_pressure import (
    PRODUCTION,
    compare,
    mine_exchange,
    production_starts,
    production_wait,
    trial,
)


class GasPressure(unittest.TestCase):
    def test_pressure_plans_guard_against_wrong_replays(self):
        for name, (seed, count, times) in PRODUCTION.items():
            self.assertTrue(all(t % 4 == 0 and 2800 <= t < 13440 for t in times))
            self.assertLessEqual(len(times) * count, 256)
            with self.assertRaisesRegex(ValueError, "Wrong start"):
                trial(None, None, None, seed + 1, production=name)
            with self.assertRaisesRegex(ValueError, "one drill family"):
                trial(None, None, None, seed, production=name, mines="one")

    def test_measure_wait_only_for_continuous_requests(self):
        def denied(tick):
            return {
                "tick": tick,
                "commands": [],
                "omissions": [
                    {
                        "tag": 9,
                        "source": 1,
                        "ability": 10,
                        "reason": "Budget { epm: true }",
                    }
                ],
            }

        final = {
            "tick": 28,
            "commands": [{"tags": [9], "source": 1, "code": 1, "ability": 10}],
        }
        self.assertEqual(
            production_wait([denied(4), denied(20), denied(24), final]),
            {"blocked_frames": 3, "longest_completed_wait": (8, 20, 28, 9, 10)},
        )
        final["commands"][0]["code"] = 3
        self.assertIsNone(
            production_wait([denied(24), final])["longest_completed_wait"]
        )

    def test_construction_cutoff_preserves_pending_sites(self):
        g = {
            "buildings": [
                [0, 1, "CommandCenter", 1, 1, 0, None],
                [60, 1, "Barracks", 1, 1, 150, None],
                [70, 1, "Refinery", 2, 2, None, 100],
                [80, 2, "Factory", 1, 1, 90, None],
                [101, 1, "Starport", 1, 1, 120, None],
            ]
        }
        self.assertEqual(
            production_starts(g, 1, 100),
            [[0, "CommandCenter", 0], [60, "Barracks", None], [70, "Refinery", None]],
        )

    def test_match_settings_and_common_tick(self):
        a = {
            "binary_sha256": "a",
            "siege": {"waves": [{"tick": 320}]},
            "player_id": 1,
            "seed": 1,
            "study": {"frames": []},
            "result": "Limit",
            "stats": {"peak_gas_workers": 3, "rejected": {}, "delayed_errors": {}},
        }
        b = dict(a, binary_sha256="b")
        with self.assertRaises(ValueError):
            compare(a, a)
        with self.assertRaises(ValueError):
            compare(a, dict(b, siege={"waves": [{"tick": 340}]}))
        game = {
            "map": "Test",
            "patch": "a",
            "build": 42,
            "bases": {},
            "end": 800,
            "buildings": [
                [0, 1, "CommandCenter", 5, 5, 0, 440],
                [90, 1, "Barracks", 7, 5, None, 410],
                [0, 2, "Nexus", 1, 2, 0, 340],
                [20, 1, "Refinery", 4, 3, 200, 300],
                [20, 1, "Refinery", 7, 2, 200, 520],
                [20, 1, "Refinery", 7, 8, 200, None],
            ],
            "kills": [[520, 1, "Drone", 1, 1, "Marine", False]],
        }

        def sample(n):
            return {"used": n, "cap": n, "minerals": n, "army": n}

        camera = {"ability": None, "code": 1}
        pylon = {"ability": 881, "code": 1}
        b["study"] = {"frames": [{"tick": 440, "commands": [camera, pylon]}]}
        with (
            patch("gas_pressure.replay", return_value=game),
            patch(
                "gas_pressure.tracker",
                side_effect=[
                    {160: sample(100), 480: sample(200), 640: sample(120)},
                    {160: sample(110), 480: sample(115), 800: sample(140)},
                ],
            ),
        ):
            result = compare(a, b)
            self.assertEqual(result["candidate"]["workers_lost_since_wave"], 0)
            self.assertEqual(
                result["candidate"]["structures_lost_since_wave"],
                [[440, "CommandCenter"]],
            )
            self.assertFalse(result["candidate"]["enemy_structure_kills_since_wave"])
            game["kills"].extend(
                [
                    [240, 1, "Drone", 1, 1, "Marine", False],
                    [440, 1, "Drone", 1, 1, "Marine", False],
                ]
            )
        with (
            patch("gas_pressure.replay", return_value=game),
            patch(
                "gas_pressure.tracker",
                return_value={160: sample(100), 480: sample(110)},
            ),
        ):
            clipped = compare(a, b)["candidate"]
            self.assertEqual(clipped["workers_lost_since_wave"], 1)
            self.assertEqual(clipped["workers_lost_through_sample"], 2)
        self.assertEqual(result["ticks"], [160, 480])
        self.assertEqual(result["candidate"]["after"], sample(115))
        self.assertEqual(
            result["first_changed_commands"], (None, dict(pylon, tick=440))
        )
        self.assertEqual(result["spending_ticks"], [160, 480])
        self.assertEqual(result["baseline"]["spending"]["capped"], 1)
        self.assertEqual(result["candidate"]["spending"]["capped"], 2)
        self.assertEqual(result["candidate"]["spending"]["mean_army"], 112.5)
        self.assertEqual(result["baseline"]["workers_lost_through_sample"], 0)

    def test_mine_exchange_is_local_and_uses_the_common_end(self):
        mine = "WidowMineBurrowed"
        kills = [
            [99, 1, "Probe", 0, 0, mine],
            [100, 1, "Probe", 0, 0, mine],
            [324, 1, "Probe", 0, 1, mine],
            [325, 1, "Probe", 0, 2, mine],
            [326, 1, "Probe", 30, 0, mine],
            [327, 1, "Probe", 0, 0, "Marine"],
            [328, 2, "SCV", 0, 0, mine],
            [330, 2, mine, 0, 0, "Stalker"],
            [331, 2, mine, 0, 0, "Probe"],
        ]
        self.assertEqual(
            mine_exchange({"kills": kills}, 1, (0, 0), 100, 330),
            {
                "worker_loss_offsets": [0, 224, 225],
                "after_ten_seconds": 1,
                "mines_cleared": [[230, "Stalker"]],
            },
        )
