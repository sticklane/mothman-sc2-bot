import unittest

from map_orders import evaluate, landmarks, observed_positions, records, zone


class Locations(unittest.TestCase):
    def setUp(self):
        self.units = {
            1: [1, 0, "Nexus", 0, 0, None, []],
            2: [2, 0, "Hatchery", 100, 0, None, []],
            3: [1, 400, "Nexus", 25, 0, 500, []],
            4: [1, 600, "Nexus", 25, 0, None, []],
            5: [1, 700, "Nexus", 50, 0, None, []],
            6: [1, 100, "Zealot", 10, 10, None, []],
        }
        self.sites = landmarks(self.units)

    def test_base_order_and_lane_orientation(self):
        self.assertEqual(zone((25, 0), 1, 300, self.sites), "home center")
        self.assertEqual(zone((25, 0), 2, 400, self.sites), "enemy base 2")
        self.assertEqual(zone((51, 1), 1, 700, self.sites), "own base 3")
        self.assertEqual(zone((50, 30), 1, 300, self.sites), "middle left")
        self.assertEqual(zone((50, 30), 2, 300, self.sites), "middle right")

    def test_study_positions_retain_idle_actors_and_validate_ownership_and_lifetime(
        self,
    ):
        live = [2**32 + 6, False, 73, 8, 5, 100]
        frames = [
            {
                "tick": t,
                "units": [
                    live,
                    [6, True, 73, 0, 0, 1],
                    [3, False, 59, 25, 0, 1],
                    [99, False, 73, 0, 0, 1],
                    [5, False, 59, 50, 0, 0],
                ],
            }
            for t in (4, 240, 480, 720)
        ]
        self.assertEqual(
            list(observed_positions(frames, self.units, 1)),
            [(240, 6, 8, 5), (480, 6, 8, 5), (480, 3, 25, 0), (720, 6, 8, 5)],
        )

    def test_order_is_not_movement(self):
        data = {"units": self.units, "positions": [(240, 6, 1, 1), (480, 6, 1, 1)]}
        orders = [
            (230, 1, [6], "move", None, (0, 0)),
            (250, 1, [6], "attack", None, (97, 0)),
            (255, 1, [6], "move", None, (0, 0)),
        ]
        first, following = records(data, orders, 1, 700, "PvZ")
        self.assertEqual(first[-4:-2], ("move", "own base 1"))
        self.assertEqual(first[-1]["order"], "attack")
        self.assertEqual(first[-1]["destination"], "enemy base 1")
        self.assertEqual(first[-1]["movement"], "stationary sample")
        self.assertNotIn("order", following[-1])
        self.assertNotIn("arrival", following[-1])

    def test_frozen_training(self):
        with self.assertRaises(ValueError):
            evaluate([("train", "A", []), ("validation", "A", [])])
        with self.assertRaises(ValueError):
            evaluate([("validation", "B", []), ("train", "A", [])])
