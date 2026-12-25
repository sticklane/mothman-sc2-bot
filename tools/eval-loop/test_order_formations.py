import unittest

from melee_contact import change, coverage
from mine_formations import formations
from order_formations import attacks


class OrderFormationsTest(unittest.TestCase):
    def test_group_orders_count_recipients_and_track_the_issued_loop(self):
        def event(tag, order, previous="unknown", band=0):
            labels = {"contact": ("zergling", band, 1, 2), "order": order}
            return (
                (
                    "ZvZ",
                    "zergling",
                    0,
                    480,
                    1,
                    (tag << 18) + 3,
                    516,
                    previous,
                    None,
                    True,
                    labels,
                ),
                [],
            )

        rows = [
            event(15, "attack"),
            event(29, "target"),
            event(4, "move"),
            event(14, "attack", "move"),
            event(20, "target", band=1),
        ]
        self.assertEqual(
            list(attacks(rows, "zergling", "zergling", 0, "unknown")),
            [(480, 15, 516, "attack"), (480, 29, 516, "target")],
        )

    def test_observed_actor_wins_before_identical_roster_is_removed(self):
        game = {
            "bases": {"1": ["Z"], "2": ["Z"]},
            "buildings": [],
            "kills": [],
            "positions": [
                [480, 1, "Zergling", 3, 2, 1],
                [480, 1, "Zergling", 4, 2, 2],
                [480, 2, "Zergling", 5, 2, 3],
            ],
            "patch": "sample",
        }

        def mine(actors):
            return list(formations("game", game, matchup="ZvZ", actors=actors))

        (row,) = mine({480: {(1, 2)}})
        self.assertEqual(row[0], 2)
        self.assertEqual(row[1]["units"][1], [1, 105, -1, 0])
        self.assertEqual(mine({480: {(2, 2)}}), [])
        self.assertEqual(mine({240: {(1, 2)}}), [])

    def test_contact_counts_unique_units(self):
        units = {i: [35, 0, x, 0] for i, x in enumerate([2, 2, 3, 4, 5])}
        self.assertEqual(coverage(units, [0, 1, 9], [2, 3, 4]), [2, 2])

    def test_first_command_must_have_identical_observations(self):
        control = {
            "frames": {0: {}},
            "orders": [],
            "history": {4: "a", 8: "b", 12: "c"},
            "result": {},
        }
        trial = {**control, "orders": [[16, [1]]], "history": {4: "a", 8: "b", 12: "z"}}
        self.assertEqual(change(control, trial), 8)
        trial["history"][8] = "mismatch"
        with self.assertRaisesRegex(ValueError, "before command"):
            change(control, trial)
