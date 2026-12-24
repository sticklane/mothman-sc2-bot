import unittest

from cannon_contact import CASES, scenario, score


class CannonContactTest(unittest.TestCase):
    def test_one_change_at_a_time(self):
        front = {k: scenario(k)["front"] for k in CASES}
        site = front["site"]
        self.assertEqual(front["decoy"], site[:3])
        self.assertEqual(front["single"], site[:4])
        for key, field, value in (("early", "tick", 1824), ("flank", "dx", 3.5)):
            self.assertEqual(
                front[key], site[:3] + [{**site[3], field: value}] + site[4:]
            )

    def test_finishing_an_existing_gateway_is_not_rebuilding(self):
        game = {
            "buildings": [
                [805, 1, "Gateway", 39, 53, 1845, 3075],
                [1898, 1, "Gateway", 44, 51, 3200, None],
                [3125, 1, "Gateway", 39, 53, None, 3222],
                [3400, 1, "Gateway", 51, 41, 4440, None],
                [4700, 1, "Assimilator", 46, 39, None, None],
                [4800, 2, "Gateway", 39, 53, None, 4900],
            ],
            "kills": [[3075, 1, "Gateway"], [3222, 1, "Gateway"], [4900, 2, "Gateway"]],
            "born": [
                [2462, 2, "PhotonCannon", 44, 56],
                [2500, 1, "Zealot", 40, 52],
                [5050, 1, "Zealot", 51, 42],
            ],
        }
        row = score(game, 1)
        self.assertEqual(row["lost_foundations"], {"Gateway": 1})
        self.assertEqual(row["completed_replacements"], [4440])
        self.assertEqual(row["later_zealots"], [5050])
        self.assertEqual(row["cannons"], [(2462, 44, 56)])
