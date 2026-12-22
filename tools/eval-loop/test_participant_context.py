import unittest

from choice_contacts import WINDOW, participant_context
from choice_report import participant_columns, participant_rows


class ParticipantTests(unittest.TestCase):
    def setUp(self):
        self.units = {
            1: [1, 0, "Marine", 0, 0, None, []],
            2: [2, 0, "Banshee", 0, 0, 121, []],
            3: [1, 0, "SCV", 0, 0, 125, []],
            4: [1, 0, "Marine", 0, 0, None, []],
            5: [
                1,
                0,
                "SiegeTank",
                0,
                0,
                None,
                [(90, "SiegeTankSieged"), (110, "SiegeTank")],
            ],
            6: [1, 0, "SCV", 0, 0, 99, []],
            7: [1, 102, "Marine", 0, 0, None, []],
        }

    def run_window(self, orders, events):
        return participant_context(
            self.units,
            {1: (), 2: (), 5: ()},
            {1},
            {2},
            1,
            100,
            (10, 10),
            orders,
            events,
        )

    def test_same_actor_can_be_ordered_kill_and_die(self):
        orders = [
            (94, 1, (1, 3, 4, 5, 6), "attack", None, (9, 9)),
            (95, 1, (1, 3), "target", 2, None),
        ]
        events = [
            (121, "kill", 1, 3, 2, 11, 10, None),
            (125, "kill", 2, None, 3, 10, 10, None),
        ]
        row = self.run_window(orders, events)
        self.assertEqual(row["prior"], self.run_window(orders, [])["prior"])
        self.assertEqual(row["prior"]["unlocated"], {"scv": 1, "marine": 1})
        self.assertEqual(row["prior"]["elsewhere"], {"siegetanksieged": 1})
        self.assertEqual(row["after"]["unlocated"], {"scv": 1})
        self.assertEqual(row["after"]["ordered"], {"scv": 1})
        self.assertEqual(row["after"]["deaths"], row["after"]["killers"])

    def test_time_side_type_distance_and_full_tags(self):
        orders = [
            (99, 1, (3,), "target", 99, None),
            (99, 1, (3,), "attack", None, (40, 15)),
            (99, 1, (3,), "move", None, (10, 10)),
            (99, 2, (3,), "target", 2, None),
            (99, 1, (2, 7, 3 + (1 << 18)), "target", 2, None),
            (100, 1, (3,), "target", 2, None),
            (99 - WINDOW, 1, (3,), "target", 2, None),
        ]
        events = [
            (100, "product", 1, 3, 9, 10, 10, "AutoTurret"),
            (104, "kill", 1, 7, 2, 10, 10, None),
            (111, "kill", 2, 2, 3, 40, 10, None),
            (100 + WINDOW, "kill", 1, 4, 2, 10, 10, None),
            (120, "kill", 1, 5, 2, 10, 10, None),
        ]
        row = self.run_window(orders, events)
        self.assertEqual(row["prior"]["unlocated"], {})
        self.assertEqual(row["after"]["unlocated"], {})
        self.assertEqual(row["after"]["elsewhere"], {"siegetanksieged": 1})
        self.assertEqual(row["after"]["ordered"], {})

    def test_unavailable_is_not_zero_and_perspectives_are_not_counted_twice(self):
        unknown = self.run_window(None, [])
        known = self.run_window([], [])
        scene = {
            "t": 100,
            "xy": [0, 0],
            "match": "TvT",
            "parallel": 1,
            "participants": {"own": unknown, "enemy": known},
        }
        game = {
            "key": "replay",
            "patch": "patch",
            "year": 2025,
            "rows": [dict(scene, side=i) for i in (1, 2)],
        }
        (row,) = participant_rows([game])
        self.assertIsNone(row["pro_own_ordered_unlocated"])
        self.assertIsNone(row["pro_own_ordered_involved"])
        self.assertEqual(row["pro_enemy_ordered_unlocated"], "0")
        self.assertEqual(row["pro_own_involved_unlocated"], "0")
        self.assertIsNone(participant_columns({})["pro_own_involved_unlocated"])


if __name__ == "__main__":
    unittest.main()
