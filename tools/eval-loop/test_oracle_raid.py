import unittest

from oracle_raid import summarize


class OracleRaid(unittest.TestCase):
    def test_separate_contact_cast_outcome_and_cost_at_home(self):
        start = dict(age=0, orders=[], at_line=False, near_drone=False, drones=20, probe_tags=[1, 2, 3], dead_tags=[], all_orders=[],
                     oracles=[1, 2], guards=3, lings=6, beam=False, rejected=[])
        rows = [
            start,
            dict(start, age=112, all_orders=[882, 2375], beam=True, orders=[2375], rejected=[(2375, 2)]),
            dict(start, age=224, at_line=True),
            dict(start, age=336, at_line=True, near_drone=True, dead_tags=[2, 99]),
            dict(start, age=448, near_drone=True, drones=17, probe_tags=[1, 4, 5], oracles=[2], lings=0),
        ]
        self.assertEqual(summarize(rows), {
            "first_oracle_order_seconds": 5, "beam_order_seconds": 5, "arrival_seconds": 10,
            "seconds_near_drones": 5, "first_drone_kill_seconds": 20, "drones_lost": 3,
            "probes_lost": 1, "probes_added": 2, "commands_sent": 2, "oracles_left": 1, "guards_left": 3, "lings_left": 0, "rejected": 1,
        })
        idle = summarize([start, dict(start, age=112)])
        for key in ("arrival_seconds", "first_drone_kill_seconds", "first_oracle_order_seconds",
                    "beam_order_seconds"):
            self.assertIsNone(idle[key])
        self.assertEqual(idle["seconds_near_drones"], 0)
