import unittest
from unittest.mock import patch

import expansion_recovery as recovery


def frame(tick, order, *, x=30, tag=2, target=9, buffs=()):
    return {
        "tick": tick,
        "halls": [[1, 0, 0, 12, 16]] + ([[tag, x, 0, 3, 16]] if tick else []),
        "workers": [[5, x, 2, order, target, list(buffs)]],
        "minerals": [[9, 30, 6]],
        "enemies": [[18, 30.5, 0.5, 20], [45, 32.5, 1, 21]],
    }


class ExpansionTests(unittest.TestCase):
    def test_distinguish_staffing_from_local_pickup(self):
        frames = [
            frame(0, 0),
            frame(8, 299, target=2, buffs=[271]),
            frame(16, 298),
            frame(24, 299, target=2, buffs=[271]),
        ]
        self.assertEqual(
            recovery.expansions(frames),
            [{"xy": [30, 0], "seen": 8, "staffed": 8, "returning": 24}],
        )

    def test_do_not_join_unrelated_orders(self):
        start = [frame(0, 0), frame(8, 298)]
        for end in (
            [frame(16, 299, target=1, buffs=[271])],
            [frame(16, 299, target=2, buffs=[273])],
            [frame(16, 299, target=2, buffs=[271], x=60)],
            [frame(16, 299, target=3, tag=3, buffs=[271])],
            [frame(16, 16), frame(24, 299, target=2, buffs=[271])],
        ):
            self.assertTrue(
                all(s["returning"] is None for s in recovery.expansions(start + end))
            )

    def test_first_foundation_with_replacement(self):
        block = [8, 2, "CommandCenter", 30, 0, 48, 50, 3]
        frames = [
            frame(0, 23, target=21),
            frame(8, 23, target=22),
            frame(16, 23, target=21),
            frame(24, 23, target=22),
            frame(32, 23, target=22),
            frame(48, 23, target=23),
        ]
        frames[3]["enemies"] = [[45, 31, 1, 22]]
        frames[4]["enemies"] = [[18, 30.5, 0.5, 20], [45, 31, 1, 22], [45, 34, 0, 24]]
        frames[5]["enemies"][-1][-1] = 23
        self.assertEqual(
            recovery.builder_contacts(frames, block, 64),
            [
                {"tag": 21, "seen": 8, "first_run_end": 16, "attack": 16},
                {"tag": 22, "seen": 32, "first_run_end": 32, "attack": 32},
            ],
        )
        block[5:7] = [None, 8]
        self.assertEqual(recovery.builder_contacts(frames, block, 64), [])

    def test_short_glimpse_before_scout_leaves(self):
        block = [885, 2, "CommandCenter", 30, 0, 2485, None, 3]
        frames = [frame(t, 16) for t in range(880, 913)]
        for f in frames:
            if f["tick"] > 890:
                f["enemies"] = []
        frames.append(frame(2480, 16))
        self.assertEqual(
            recovery.builder_contacts(frames, block, 8064),
            [{"tag": 21, "seen": 885, "first_run_end": 890, "attack": None}],
        )

    def test_reject_unmatched_pairs(self):
        original = ({"block": [885, 30, 0]}, [0, 8], {"sha": "a"})
        for altered in [
            original,
            ({"block": [895, 30, 0]}, [0, 8], {"sha": "b"}),
            (original[0], [0, 16], {"sha": "b"}),
        ]:
            with (
                patch.object(recovery, "review", side_effect=[original, altered]),
                self.assertRaises(ValueError),
            ):
                recovery.pair("a", "b", 1)
