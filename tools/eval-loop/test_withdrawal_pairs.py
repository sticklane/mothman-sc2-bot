import unittest

from withdrawal_pairs import match, native, summary, windows


class WithdrawalTest(unittest.TestCase):
    def setUp(self):
        self.threats = [(0, 0)]
        self.actors = {
            1: ("Marine", (4, 0)),
            2: ("Marine", (4, 1)),
            3: ("Marauder", (4, 0)),
        }
        self.move = (5, [1], "move", (8, 0))

    def test_later_movement_does_not_disqualify_peer(self):
        events = [self.move, (6, [1], "move", (9, 0)), (8, [2], "move", (10, 0))]
        scene = match(self.actors, self.threats, events, {2: 10})
        self.assertEqual(scene["pulled"], 2)
        (pair,) = scene["pairs"]
        self.assertEqual(
            (pair["actor"], pair["peer"], pair["peer_later_move"]), (1, 2, 8)
        )
        counts = summary({"a": [scene], "b": []})
        self.assertEqual(counts["deaths"], [0, 1])
        self.assertEqual(counts["matched_games"], 1)
        self.assertEqual(counts["subgroup"], 1)

    def test_unavailable_or_distant_peer_is_never_used(self):
        self.actors.update({4: ("Marine", (-4, 0)), 5: ("Marine", (6, 0))})
        for events, lost in (
            ([self.move], {2: 5}),
            ([self.move, (5, [2], "move", (10, 1))], {}),
        ):
            self.assertFalse(match(self.actors, self.threats, events, lost)["pairs"])

    def test_closing_on_another_threat_is_not_withdrawing(self):
        threats = [(0, 0), (10, 0)]
        self.assertFalse(match(self.actors, threats, [self.move], {})["pulled"])
        for kind, dest in (("attack", (8, 0)), ("move", (5, 0)), ("target", None)):
            self.assertFalse(
                match(self.actors, self.threats, [(4, [1], kind, dest)], {})["pulled"]
            )

    def test_missing_orders_and_short_windows(self):
        data = {
            "units": {
                k: [1, 0, typ, 0, 0, None, []] for k, (typ, xy) in self.actors.items()
            },
            "positions": [(240, k, *xy) for k, (typ, xy) in self.actors.items()],
        }
        data["units"][9] = [2, 0, "Zergling", 0, 0, None, [(239, "Baneling")]]
        data["positions"].append((240, 9, 0, 0))
        self.assertFalse(list(windows(data, [], {}, 479, "Baneling")))
        (window,) = windows(data, [], {}, 480, "Baneling")
        self.assertFalse(window["actions"])
        data["units"][1][5] = 260
        self.assertFalse(list(windows(data, [], {}, 480, "Baneling")))
        events = [(245, 1, [1], "move", None, (8, 0))]
        (window,) = windows(data, events, {1: 260}, 480, "Baneling")
        self.assertEqual(window["pairs"][0]["death_offsets"], [20, None])

    def test_drill_uses_preorder_frame_and_full_tags(self):
        front = {
            "guards": [1, 2, 3],
            "attackers": [9],
            "initial": [[48], [48], [51], [9]],
            "samples": [
                [4, [[2, 4, 1], [3, 4, 0], [1, 4, 0]], [[9, 0, 0]]],
                [244, [], []],
            ],
            "orders": [[4, 16, [1], [8, 0], False], [94, 16, [2], [10, 0], False]],
            "death_ticks": {"1": 245, "2": 244},
        }
        result = native(front, "Baneling")
        self.assertEqual(result["pulled"], 1)
        self.assertEqual(result["pairs"][0]["death_offsets"], [None, 240])
        front["samples"][0][1].pop()
        with self.assertRaisesRegex(ValueError, "missing"):
            native(front, "Baneling")
