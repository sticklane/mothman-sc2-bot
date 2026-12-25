import unittest

from order_pressure import window


def attack(tick, *tags):
    return tick, 1, tags, "attack", None, (4.0, 8.0)


class Pressure(unittest.TestCase):
    def test_count_exact_all_member_repeats_only(self):
        batch = [
            attack(0, 1),
            attack(4, 1, 2),
            attack(8, 1, 2),
            attack(12, 1, 2),
            attack(16, 1, 2),
        ]
        result = window(batch, 12, 3)
        self.assertEqual(result["end"], 8)
        self.assertEqual(result["partial"], {"attack": 1})
        self.assertEqual(result["repeated"], {"attack": 1})
        self.assertEqual(result["top_repeat_recipients"], [(1, 1), (2, 1)])
        self.assertIsNone(window(batch, 12, 4))

    def test_unknown_selection_other_order_and_stale_evidence(self):
        batch = [
            attack(0, 1),
            attack(4),
            attack(8, 1),
            (10, 1, (1,), "target", 9, None),
            attack(12, 1),
            attack(32, 1),
        ]
        result = window(batch, 40, 6)
        self.assertEqual(result["unknown_selections"], 1)
        self.assertFalse(result["repeated"])

    def test_repeat_can_start_outside_window(self):
        batch = [attack(0, 1), attack(8, 2), attack(12, 1)]
        self.assertEqual(window(batch, 8, 2)["repeated"], {"attack": 1})
