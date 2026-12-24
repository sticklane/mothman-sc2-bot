import unittest

from expansion_contact import SITE, outcome, scenario


class ExpansionContactTest(unittest.TestCase):
    def test_failed_foundation_and_replacement_are_not_holds(self):
        main = [0, 1, "CommandCenter", 141, 38, 0, None, 1]
        original = [2148, 1, "CommandCenter", 117, 28, 3748, 3798, 2]
        replacement = [4258, 1, "CommandCenter", 117, 28, 5858, None, 3]
        self.assertFalse(outcome([replacement, main, original], 1)["held"])
        self.assertTrue(outcome([main, replacement], 1)["held"])
        original[5:7] = [None, None]
        self.assertFalse(outcome([main, original], 1)["held"])
        with self.assertRaises(ValueError):
            outcome([main, original], 2)

    def test_commitment_and_attack_move_are_separate(self):
        case = scenario("contact")
        self.assertTrue(case["attack_base"])
        self.assertEqual(case["natural"], SITE)
        self.assertEqual(case["front"][0]["count"], 8)
        self.assertNotIn("attack_base", scenario("advance"))
        self.assertNotEqual(scenario("main")["natural"], SITE)
        self.assertEqual(len(scenario("split")["front"]), 2)
