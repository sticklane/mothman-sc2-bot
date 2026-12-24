import unittest

from mobility_drill import (
    arrivals,
    compare,
    departure_delays,
    first_crossings,
    research,
    zealot_support,
)


class MobilityDrill(unittest.TestCase):
    def test_delay_starts_at_distant_receipt_and_excludes_units_that_left(self):
        units = [[i, False, 74, 0, 0, 150] for i in range(1, 8)]
        units.append([8, False, 73, 20, 0, 150])
        attack = {
            "ability": 23,
            "queue": False,
            "code": 1,
            "tags": [1, 2],
            "point": [12, 0],
        }
        orders = [
            attack,
            dict(attack, tags=[3], queue=True),
            dict(attack, tags=[4], code=7),
            dict(attack, tags=[5], point=[3, 0]),
            dict(attack, tags=[6], ability=16, point=None, target=8),
        ]
        moved = [units[0], [2, False, 74, 5, 0, 150], *units[2:]]
        frames = [
            {"tick": 0, "units": units, "commands": []},
            {"tick": 800, "units": units, "commands": orders},
            {"tick": 1468, "units": moved, "commands": [attack]},
            {"tick": 1472, "units": units, "commands": []},
            {"tick": 1476, "units": units, "commands": []},
        ]
        self.assertEqual(departure_delays(frames[:-2]), [])
        self.assertEqual(
            departure_delays(frames),
            [{"tick": 1472, "tag": i, "kind": 74, "order": 800} for i in (1, 6)],
        )

    def test_crossings_count_each_unit_once_and_include_nearby_reinforcements(self):
        a = [1, False, 73, 50, 0, 50]
        b = [2, False, 73, 49, 0, 50]
        enemy = [3, True, 74, 50, 0, 50]
        frames = [
            {"tick": 4, "units": [a, b, enemy]},
            {
                "tick": 8,
                "units": [
                    a,
                    [2, False, 73, 51, 0, 50],
                    [4, False, 74, 52, 0, 50],
                    [5, False, 83, 85, 0, 50],
                ],
            },
        ]
        events = first_crossings(frames, [["P", 0, 0], ["T", 100, 0]])
        self.assertEqual(arrivals(events, 4), {"solo": 0, "same": 1, "mixed": 0})
        self.assertEqual(arrivals(events, 8), {"solo": 1, "same": 1, "mixed": 2})

    def test_nearby_army_uses_earlier_frame_own_units_and_loss_location(self):
        local = [1, False, 73, 10, 0, 50]
        trace = [
            {},
            {
                "units": [
                    local,
                    [2, True, 73, 10, 0, 50],
                    [3, False, 84, 10, 0, 50],
                    [4, False, 83, 21, 0, 50],
                ]
            },
        ]
        kills = [
            [49, 1, "Zealot", 10, 0],
            [49, 2, "Zealot", 10, 0],
            [40, 1, "Zealot", 10, 0],
        ]
        result = zealot_support(trace, kills, 1)
        self.assertEqual(result["1-3"], 1)
        self.assertEqual(result["unknown"], 1)
        self.assertEqual(sum(result.values()), 2)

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
        base = (
            [1, 2],
            [(4, "a")],
            {
                "gateway_starts": [],
                "trade": -75,
                "end_tick": 12,
                "departure_delays": [],
            },
            [],
            1,
            [],
        )
        new = (
            [1, 2],
            [(4, "a"), (8, "b")],
            {
                "gateway_starts": [[9, 12, 20]],
                "trade": -25,
                "end_tick": 12,
                "departure_delays": [{"tick": 16}],
            },
            [[11, 1, "Probe", 0, 0, "Marine", False]],
            1,
            [],
        )
        diff = compare(base, new)
        self.assertEqual(diff["first_changed_order"], 8)
        self.assertEqual(diff["candidate_at_tick"]["departure_delays"], 0)
        self.assertEqual(diff["trade_delta"], 50)
        self.assertEqual(diff["candidate_at_tick"]["probe_losses"], 1)
        self.assertEqual(diff["candidate_at_tick"]["gateways_started"], 1)
        base[2]["end_tick"] = 8
        shorter = compare(base, new)
        self.assertEqual(shorter["candidate_at_tick"]["gateways_started"], 0)
        self.assertIsNone(shorter["trade_delta"])
        self.assertEqual(shorter["candidate_at_tick"]["probe_losses"], 0)
        with self.assertRaises(ValueError):
            compare(base, ([2, 1], new[1], new[2]))
