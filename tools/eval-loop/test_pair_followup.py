import unittest

from pair_followup import follow, merge_evidence


class PairFollowupTests(unittest.TestCase):
    def setUp(self):
        self.units = {
            1: [1, 10, "HighTemplar", 0, 0, 300, []],
            2: [1, 20, "DarkTemplar", 0, 0, 300, []],
            3: [1, 100, "Archon", 0, 0, None, []],
            4: [2, 1, "Zergling", 0, 0, None, []],
        }

    @staticmethod
    def event(kind, i, t=300, x=1):
        return {
            "_gameloop": t,
            "_event": "NNet.Replay.Tracker.SUnit" + kind + "Event",
            "m_unitTagIndex": 0,
            "m_unitTagRecycle": i,
            "m_x": x,
            "m_y": 1,
        }

    def test_completion_requires_both_uncredited_removals(self):
        events = [
            self.event("Init", 3, 100),
            self.event("Done", 3),
            self.event("Died", 1),
        ]
        second = self.event("Died", 2)
        (valid,) = merge_evidence([*events, second], self.units)
        self.assertEqual(valid["tags"], [1, 2])
        for other in (
            dict(second, m_killerPlayerId=2),
            self.event("Died", 2, x=6),
            self.event("Died", 2, t=301),
            self.event("Died", 5),
        ):
            self.assertFalse(list(merge_evidence([*events, other], self.units)))
        self.units[2][0] = 2
        self.assertFalse(list(merge_evidence([*events, second], self.units)))

    def test_follow_only_in_window_and_full_tags(self):
        scene = {"loop": 20, "interaction": {"loop": 80, "tags": [1, 4]}}
        events = [
            [t, "target", 1, i, 2, 1, 1, None]
            for t, i in [(20, 1), (50, 3), (60, 1), (801, 1)]
        ]
        merge = {"kind": "merge", "tags": [1, 2], "start": 100, "loop": 300}
        rows = follow(scene, self.units, events, [merge])["events"]
        self.assertEqual([r["loop"] for r in rows], [60, 300])
