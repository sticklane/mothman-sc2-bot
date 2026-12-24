import unittest

from rush_pursuit import contact, scenario


class PursuitTest(unittest.TestCase):
    def test_defender_controls_change_one_thing(self):
        pair = scenario("pair")
        self.assertEqual(pair | {"kite": False}, scenario("still"))
        self.assertEqual(pair["front"], scenario("late")["front"][:1])
        self.assertGreater(
            scenario("late")["front"][1]["tick"], pair["front"][0]["tick"]
        )
        self.assertEqual(scenario("third")["front"][0]["count"], 3)

    def test_only_living_nearby_attackers_count(self):
        sample = {
            "tick": 4200,
            "units": [
                [1, True, 74, 0, 0, 160],
                [2, False, 48, 6, 0, 12],
                [3, False, 48, 8, 0, 45],
                [4, False, 48, 30, 0, 45],
                [5, False, 48, 3, 0, 0],
                [6, True, 48, 1, 0, 45],
            ],
        }
        self.assertEqual(contact([sample]), (4200, 2))
        sample["units"][1][5] = 0
        with self.assertRaisesRegex(ValueError, "no Marine"):
            contact([sample])
