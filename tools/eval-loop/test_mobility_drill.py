import unittest

from mobility_drill import compare, research


class MobilityDrill(unittest.TestCase):
    def test_completion_requires_both_a_receipt_and_our_replay_event(self):
        stats = {"charge_order": 12, "charge_complete": 20}
        samples = [
            {"tick": 12, "commands": [{"source": 1, "ability": 1592, "code": 1}]}
        ]
        game = {"upgrades": [[20, 1, "Charge"]]}
        self.assertEqual(research(stats, samples, game, 1), 20)
        self.assertIsNone(research({}, [], game, 2))
        with self.assertRaises(ValueError):
            research(stats, samples, game, 2)
        with self.assertRaises(ValueError):
            research(stats, samples * 2, game, 1)
        samples[0]["commands"][0]["code"] = 5
        with self.assertRaises(ValueError):
            research(stats, samples, game, 1)

    def test_pair_requires_same_spawns_and_catches_extra_orders(self):
        base = ([1, 2], [(4, "a")], {"trade": -75, "end_tick": 12}, [], 1)
        new = (
            [1, 2],
            [(4, "a"), (8, "b")],
            {"trade": -25, "end_tick": 12},
            [[11, 1, "Probe", 0, 0, "Marine", False]],
            1,
        )
        diff = compare(base, new)
        self.assertEqual(diff["first_changed_order"], 8)
        self.assertEqual(diff["trade_delta"], 50)
        self.assertEqual(diff["candidate_at_tick"]["probe_losses"], 1)
        base[2]["end_tick"] = 8
        shorter = compare(base, new)
        self.assertIsNone(shorter["trade_delta"])
        self.assertEqual(shorter["candidate_at_tick"]["probe_losses"], 0)
        with self.assertRaises(ValueError):
            compare(base, ([2, 1], new[1], new[2]))
