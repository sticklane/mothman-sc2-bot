import unittest

from larva_capacity import measure, totals


def event(t, tag, unit=None, x=0, kind="Born", recycle=1, side=1):
    return {
        "_gameloop": t,
        "_event": f"SUnit{kind}Event",
        "m_unitTagIndex": tag,
        "m_unitTagRecycle": recycle,
        "m_controlPlayerId": side,
        "m_unitTypeName": unit,
        "m_x": x,
        "m_y": 0,
    }


def check(events, start=10, end=30):
    return measure(events, lambda i, r: (i, r), 1, start, end)


class LarvaCapacityTests(unittest.TestCase):
    def test_initial_stock_hatch_and_egg_reversion(self):
        events = [
            event(0, 1, b"Hatchery"),
            event(0, 2, b"Larva"),
            event(0, 3, b"Larva"),
            event(5, 4, b"Larva"),
            event(12, 1, b"Lair", kind="TypeChange"),
            event(16, 4, b"Egg", kind="TypeChange"),
            event(21, 4, b"Larva", kind="TypeChange"),
            event(21, 4, kind="Died"),
            event(22, 4, b"Larva", recycle=2),
            event(30, 3, b"Egg", kind="TypeChange"),
        ]
        (row,) = check(events)["halls"]
        self.assertEqual(row["observed_loops"], 20)
        self.assertEqual(row["capped_loops"], 14)
        self.assertEqual(row["eggs_started"], 1)
        self.assertEqual(row["born"], 1)

    def test_expansion_completion_loss_and_clipped_window(self):
        events = [
            event(0, 1, b"Hatchery"),
            event(2, 2, b"Hatchery", x=40, kind="Init"),
            event(10, 3, b"Larva", x=40),
            event(11, 4, b"Larva", x=40),
            event(11, 2, kind="Done"),
            event(13, 5, b"Larva", x=40),
            event(13, 6, b"Larva", x=40),
            event(14, 7, b"Larva", x=40, side=2),
            event(24, 2, kind="Died"),
        ]
        data = check(events)
        self.assertEqual(data["unassigned_larvae"], 1)
        main, natural = data["halls"]
        self.assertEqual(main["born"], 0)
        self.assertEqual(natural["observed_loops"], 13)
        self.assertEqual(natural["capped_loops"], 11)
        self.assertEqual(natural["born"], 3)

    def test_ambiguous_and_distant_births_do_not_count(self):
        events = [
            event(0, 1, b"Hatchery"),
            event(0, 2, b"Hatchery", x=12),
            event(10, 3, b"Larva", x=6),
            event(11, 4, b"Larva", x=28),
            event(12, 5, b"Larva", x=7),
        ]
        data = check(events)
        self.assertEqual(data["unassigned_larvae"], 2)
        self.assertEqual([h["born"] for h in data["halls"]], [0, 1])

    def test_totals_keep_denominator_and_reject_duplicate_or_other_build(self):
        a = dict(check([event(0, 1, b"Hatchery")]), replay="a", build=1)
        b = dict(check([event(12, 2, b"Larva")]), replay="b", build=1)
        summary = totals([a, b])
        self.assertEqual(summary["games_without_halls"], 1)
        self.assertEqual(summary["unassigned_larvae"], 1)
        self.assertEqual(summary["observed_loops"], 20)
        with self.assertRaisesRegex(ValueError, "duplicate"):
            totals([a, a])
        with self.assertRaisesRegex(ValueError, "build"):
            totals([a, dict(b, build=2)])
