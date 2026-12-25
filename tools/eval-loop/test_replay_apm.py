import unittest

from replay_apm import peak, summary


class ReplayRates(unittest.TestCase):
    def test_exact_expiry_and_simultaneous_orders(self):
        self.assertEqual(peak([], 112), 0)
        self.assertEqual(peak([0, 0, 111, 112, 112], 112), 3)
        self.assertEqual(peak([0, 1, 1344], 1344), 2)

    def test_median_uses_native_field_and_rates_weight_time(self):
        self.assertEqual(summary([]), {"games": 0})
        games = [
            {
                "apm": apm,
                "loops": n * 1344,
                "events": {
                    "camera": 100,
                    "command": 30,
                    "target_update": 6,
                    "selection": 20,
                },
                "peak5": 4,
                "peak60": 22,
            }
            for apm, n in [(120, 1), (200, 3)]
        ]
        result = summary(games)
        self.assertEqual(result["median_sc2_apm"], 160)
        self.assertEqual(result["orders_per_minute"], 18)
        self.assertEqual(result["camera_per_minute"], 50)
