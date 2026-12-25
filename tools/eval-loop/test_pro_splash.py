import unittest
from unittest.mock import patch

from pro_splash import choices, incidents, index


class SplashTest(unittest.TestCase):
    def test_groups_by_source_recycle_side_and_tick(self):
        a, b = index("4.1"), index("4.2")
        data = {
            "units": {
                str(a): [1, 0, "SiegeTank", 0, 0, None, [[30, "SiegeTankSieged"]]],
                str(b): [1, 0, "SiegeTankSieged", 0, 0, None, []],
                "5": [2, 0, "Zealot", 0, 0, None, []],
            },
            "events": [(50, "kill", 1, x, 5, 1, 2, None) for x in (a, b)],
        }
        rows = incidents(
            data, [[50, 1, "Marine", 1, 2, "SiegeTankSieged", "4.1", "3.1", 1]]
        )
        self.assertEqual(len(rows), 2)
        self.assertEqual([len(v) for v in rows[50, 1, "SiegeTankSieged", a]], [1, 1])
        self.assertEqual([len(v) for v in rows[50, 1, "SiegeTankSieged", b]], [0, 1])

    @patch("pro_splash.positions")
    def test_comparison_requires_recent_same_type_alternative(self, positions):
        data = {"units": {"1": [1, 0, "SiegeTankSieged", 0, 0, None, []]}}
        positions.return_value = {
            240: {
                2: (1, "marine", 5, 5),
                3: (2, "zealot", 5, 6),
                4: (2, "zealot", 9, 5),
            }
        }

        def orders(t):
            return [(t, 1, [1], "target", 3, None)] * 2

        result = list(choices(data, orders(260)))
        self.assertEqual(len(result), 1)
        self.assertTrue(result[0]["near"])
        self.assertEqual(result[0]["fraction"], 0.5)
        self.assertFalse(list(choices(data, orders(286))))
        positions.return_value[240][4] = (2, "stalker", 9, 5)
        self.assertFalse(list(choices(data, orders(260))))
