import unittest

from approach_review import approaches, outcome

TAG = (1 << 32) + (8 << 18) + 1
KINDS = {110: "Roach", 48: "Marine"}


def frame(t, enemies=(), *, order=False, alive=True):
    units = [[TAG, False, 110, 6, 4, 145]] if alive else []
    units.extend([tag, True, 48, x, 4, 45] for tag, x, cell in enemies)
    return {
        "tick": t,
        "units": units,
        "enemy_cells": [(tag, cell) for tag, x, cell in enemies],
        "commands": [
            {"source": 2, "code": 1, "ability": 23, "point": [30, 4], "tags": [TAG]}
        ]
        if order
        else [],
    }


class Approaches(unittest.TestCase):
    def test_remember_visible_position_and_ignore_fog_coordinates(self):
        old = frame(0, [(1, 9, 2), (2, 10, 2), (3, 11, 2)])
        order = frame(4, [(1, 500, 1), (2, 500, 1), (3, 500, 1)], order=True)
        end = frame(228, alive=False)
        (row,) = approaches([old, order, end], KINDS)
        self.assertEqual((row["visibility"], row["oldest"]), ("lost", 4))
        self.assertEqual(outcome(row, {}), "unresolved")
        self.assertEqual(outcome(row, {TAG & 0xFFFFFFFF: 228}), "dead")
        self.assertEqual(outcome(row, {TAG & 0xFFFFFFFF: 229}), "unresolved")
        self.assertFalse(list(approaches([order, end], KINDS)))

    def test_one_interval_per_actor_and_a_censored_tail(self):
        a = frame(4, [(1, 9, 2), (2, 10, 2), (3, 11, 2)], order=True)
        b = frame(8, [(1, 9, 2)], order=True)
        c = frame(228, [(1, 9, 2), (2, 10, 2), (3, 11, 2)], order=True)
        first, last = approaches([a, b, c], KINDS)
        self.assertEqual(outcome(first, {}), "alive")
        self.assertEqual(outcome(last, {}), "truncated")
        self.assertEqual(first["visibility"], "current")
        with self.assertRaises(ValueError):
            outcome(first, {TAG & 0xFFFFFFFF: 15})

    def test_visibility_direction_expiration_and_rejected_commands(self):
        first = frame(
            0, [(1, 9, 2), (2, 10, 2), (3, 11, 2), (4, 1, 2), (5, 26, 2)], order=True
        )
        first["commands"][0]["code"] = 113
        now = frame(64, [(1, 9, 2)], order=True)
        (row,) = approaches([first, now], KINDS)
        self.assertEqual((row["visible"], row["recent"]), (1, 2))
        self.assertFalse(list(approaches([first, now], KINDS, memory=63)))
        now["enemy_cells"] = []
        with self.assertRaises(ValueError):
            list(approaches([first, now], KINDS))
