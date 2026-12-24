import unittest
from unittest.mock import patch

from gas_pressure import compare


class GasPressure(unittest.TestCase):
    def test_match_settings_and_common_tick(self):
        a = {
            "binary_sha256": "a",
            "siege": {"waves": [{"tick": 320}]},
            "player_id": 1,
            "seed": 1,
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
            "kills": [[520, 1, "Drone", 1, 1, "Marine", False]],
        }
        with (
            patch("gas_pressure.replay", return_value=game),
            patch(
                "gas_pressure.tracker",
                side_effect=[{160: 1, 480: 2, 640: 3}, {160: 4, 480: 5, 800: 6}],
            ),
        ):
            result = compare(a, b)
        self.assertEqual(result["ticks"], [160, 480])
        self.assertEqual(result["candidate"]["after"], 5)
        self.assertEqual(result["baseline"]["workers_lost_through_sample"], 0)
