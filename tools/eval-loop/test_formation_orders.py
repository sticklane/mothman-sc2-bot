import unittest

from formation_drill import moves
from formation_orders import bearing, cycles, front_cycles, nearby_orders
from formation_results import metrics, summary

UNITS = {
    k: [1 if k < 4 else 2, 0, "Marine" if k < 4 else "Zergling", 0, 0, None, []]
    for k in (1, 2, 3, 4)
}
SAMPLES = {100: {1: (0, 1), 2: (0, -1), 4: (5, 0)}}


def order(t, action, group=(1, 2), point=None, queued=False):
    direct = action == "target"
    return (
        t,
        1,
        group,
        action,
        4 if direct else None,
        point,
        queued,
        (5, 0) if direct else None,
    )


class FormationOrders(unittest.TestCase):
    def test_rotated_line(self):
        self.assertEqual(bearing((2, 2), (2, 5), (2, 10))[0], "forward")
        self.assertEqual(bearing((2, 2), (1, 2), (2, 10))[0], "across")
        self.assertIsNone(bearing((2, 2), (2, 2), (2, 10)))

    def test_move_spam_is_one_cycle(self):
        orders = [
            order(94, "attack"),
            order(100, "move", point=(-4, 2)),
            order(103, "move", point=(-5, 0)),
            order(107, "target"),
        ]
        (row,) = front_cycles(orders, UNITS, SAMPLES, 1, 16)
        self.assertEqual((row["wait"], row["resume"], row["angle"][0]), (6, 7, "back"))
        self.assertFalse(list(front_cycles(orders, UNITS, {80: SAMPLES[100]}, 1, 16)))

    def test_no_stitching_different_actors_or_queued_orders(self):
        for last in (
            order(108, "attack", (2, 3)),
            order(109, "target", queued=True),
            order(130, "target"),
        ):
            events = [order(94, "target"), order(100, "move", point=(6, 0)), last]
            self.assertFalse(list(front_cycles(events, UNITS, SAMPLES, 1, 16)))

    def test_single_peel_and_rejoin(self):
        events = [
            order(94, "target"),
            order(100, "move", (1,), (-5, 0)),
            order(110, "attack"),
        ]
        (row,) = cycles(events, UNITS, {}, 1, 300)
        self.assertEqual(
            (row["moving"], row["live"], row["original_reselected"]), (1, 2, 2)
        )

    def test_opposing_orders_require_independent_recipients(self):
        step = order(103, "move", (1,), (-3, 1))
        other = order(107, "move", (2,), (3, -1))
        (row,) = nearby_orders(
            [step, other, order(118, "attack")], UNITS, SAMPLES, 1, 16
        )
        self.assertEqual(row["opposing"], 1)
        self.assertEqual(row["trace"][-1][1], [1, 2])
        for bad in [
            [step, order(107, "move", point=(3, -1))],
            [step, order(104, "attack", (1,)), other],
        ]:
            self.assertFalse(list(nearby_orders(bad, UNITS, SAMPLES, 1, 16)))


class FormationMetrics(unittest.TestCase):
    def test_separate_paths(self):
        frame = {1: [30, 8, 10, 9], 2: [30, 0, 8, 8]}
        left, right = moves("offset_pair", frame, [1, 2], 1, 2)
        self.assertLess(left[2][0], 10)
        self.assertGreater(left[2][1], 9)
        self.assertGreater(right[2][0], 8)
        self.assertLess(right[2][1], 8)

    def test_temporary_pass_and_missing_damage(self):
        frames = {
            "4": {"1": [40, 5, 10], "2": [40, 0, 8]},
            "8": {"1": [40, 1, 8], "2": [40, 0, 9]},
            "12": {"1": [40, 10, 10], "2": [40, 0, 9]},
        }
        row = metrics(
            {
                "at": 4,
                "lead": 1,
                "relief": 2,
                "frames": frames,
                "checks": {"48": {"net": 0, "shots": 4}, "120": {"net": None}},
            },
            4,
        )
        self.assertTrue(row["passed"] and row["both_moved"])
        self.assertFalse(row["ahead_at_next_shot"])
        self.assertEqual(row["next_shot"], 8)
        row["delta"] = row.copy()
        self.assertEqual(summary([row])["net120"]["n"], 0)
