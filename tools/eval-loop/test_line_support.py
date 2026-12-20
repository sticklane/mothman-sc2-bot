import unittest

from line_support import WINDOW, contacts
from test_pair_audit import actor


def force(base, x):
    frame = {}
    for i, name in enumerate(("Nexus", "Probe", "Reaper", "Reaper", "Reaper")):
        tag = base + i
        row = actor(tag + 2**32, x + i, i > 1)
        row[2] = name
        row[5] = not i
        frame[tag] = row
    return frame


class LineTests(unittest.TestCase):
    def test_occupied_halls_and_credited_losses(self):
        frame = force(10, 0) | force(20, 40)
        frame[30] = actor(30, 8)
        left, right = contacts(
            {0: frame, 16: frame}, {11: WINDOW, 21: WINDOW + 1}, WINDOW
        )
        self.assertEqual(left["workers"], [11])
        self.assertEqual(left["lost"], [11])
        self.assertEqual(right["lost"], [])
        self.assertEqual(left["hall"], 10)
        self.assertEqual(left["local"], {"Marine": 1})
        self.assertEqual(right["elsewhere"], {"Marine": 1})
        self.assertTrue(left["parallel"] and right["parallel"])
        self.assertIn([11, 0, "Probe"], left["nearby"])

    def test_only_attacks_on_visible_targets_away_count_as_other_fights(self):
        frame = force(10, 0)
        frame[30] = actor(30, 39, target=31)
        frame[31] = actor(31, 40, True)
        (site,) = contacts({0: frame}, {}, WINDOW)
        self.assertEqual(site["away_attacks"], [[30, 31]])
        frame[31][11] = True
        (site,) = contacts({0: frame}, {}, WINDOW)
        self.assertEqual(site["away_attacks"], [])

    def test_hidden_threat_and_no_lookahead(self):
        frame = force(10, 0)
        frame[13][11] = True
        self.assertFalse(list(contacts({0: frame}, {}, WINDOW)))
        frame[13][11] = False
        frame[10][7] = False
        self.assertFalse(list(contacts({0: frame}, {}, WINDOW)))
        frame[10][7] = True
        first, again = contacts(
            {0: frame, 16: frame, WINDOW + 32: frame}, {}, WINDOW + 64
        )
        self.assertEqual(first["lost"], [])
        self.assertIsNone(again["lost"])

    def test_overlapping_halls_do_not_count_a_worker_twice(self):
        frame = force(10, 0) | force(20, 8)
        del frame[21]
        (site,) = contacts({16: frame}, {11: 16}, WINDOW + 16)
        self.assertFalse(site["parallel"])
        self.assertEqual(site["workers"], [11])
        self.assertEqual(site["lost"], [])

    def test_sighting_requires_two_actual_visitors_together(self):
        early = force(10, 0)
        early[12][3], early[13][3], early[14][3] = 20, 38, 39
        entry = force(10, 0)
        after = force(10, 0)
        after[11][14] = [[298, 501]]
        frames = {0: early, 16: entry, 16 + WINDOW: after}
        site = next(contacts(frames, {10: 16 + WINDOW}, 16 + WINDOW))
        self.assertEqual(site["prior_pair"], {"tick": 0, "tags": [12, 13]})
        self.assertTrue(site["hall_lost"])
        self.assertEqual(site["mining"], [11])
        self.assertEqual(site["observed_workers"], [11])
        del after[11]
        missing = next(contacts(frames, {}, 16 + WINDOW))
        self.assertEqual(missing["observed_workers"], [])
        self.assertEqual(missing["mining"], [])
        early[13][11] = True
        early[34] = actor(34, 20, True)
        short = next(contacts(frames, {}, 16 + WINDOW - 1))
        self.assertIsNone(short["prior_pair"])
        self.assertIsNone(short["hall_lost"])
        self.assertIsNone(short["mining"])
        early[13][11] = False
        early[10][6] = True
        self.assertIsNone(next(contacts(frames, {}, 32))["prior_pair"])

    def test_event_coverage_does_not_imply_a_final_observation(self):
        site = next(contacts({0: force(10, 0)}, {}, WINDOW))
        self.assertFalse(site["hall_lost"])
        self.assertIsNone(site["mining"])
