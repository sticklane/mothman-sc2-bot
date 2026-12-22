import unittest

from oracle_raid import queen_response, queen_start, summarize


class OracleRaid(unittest.TestCase):
    def test_separate_contact_cast_outcome_and_cost_at_home(self):
        start = dict(age=0, queen_order=None, orders=[], at_line=False, near_drone=False, drones=20, probe_tags=[1, 2, 3], dead_tags=[], all_orders=[],
                     oracles=[[0, 0, 100], [1, 0, 100]], guards=3, lings=6, beam=False, rejected=[])
        rows = [
            start,
            dict(start, age=112, all_orders=[882, 2375], beam=True, orders=[2375], rejected=[(2375, 2)]),
            dict(start, age=224, at_line=True),
            dict(start, age=336, at_line=True, near_drone=True, dead_tags=[2, 99]),
            dict(start, age=448, near_drone=True, drones=17, probe_tags=[1, 4, 5], oracles=[[2, 0, 91]], lings=0),
        ]
        self.assertEqual(summarize(rows), {
            "lowest_oracle_health": 91, "queen_order_seconds": None, "drones_lost_next_5s": None, "oracles_lost_next_5s": None,
            "first_oracle_order_seconds": 5, "beam_order_seconds": 5, "arrival_seconds": 10,
            "seconds_near_drones": 5, "first_drone_kill_seconds": 20, "drones_lost": 3,
            "probes_lost": 1, "probes_added": 2, "commands_sent": 2, "oracles_left": 1, "guards_left": 3, "lings_left": 0, "rejected": 1,
        })
        idle = summarize([start, dict(start, age=112)])
        for key in ("arrival_seconds", "first_drone_kill_seconds", "first_oracle_order_seconds",
                    "beam_order_seconds"):
            self.assertIsNone(idle[key])
        self.assertEqual(idle["seconds_near_drones"], 0)

        rows[-2].update(queen_order={"target": 1}, drones=19)
        self.assertIsNone(summarize(rows[:-1])["drones_lost_next_5s"])
        score = summarize(rows)
        self.assertEqual(score["queen_order_seconds"], 15)
        self.assertEqual(score["drones_lost_next_5s"], 2)
        self.assertEqual(score["oracles_lost_next_5s"], 1)

    def test_queen_groups_respond_to_a_casualty_with_player_vision(self):
        visible = {11: (18, 15), 12: (11, 10)}
        self.assertIsNone(queen_response([1, 2], visible, (10, 10), False))
        self.assertEqual(queen_response([1, 2], visible, (10, 10), True),
                         dict(ability=23, units=[1, 2], target=12))
        self.assertEqual(queen_response([1, 2], {}, (10, 10), True),
                         dict(ability=23, units=[1, 2], x=10, y=10))

    def test_defense_is_mirrored_with_the_minerals(self):
        for sign in (-1, 1):
            self.assertEqual(queen_start((40, 50), sign, "line"), (37, 50 + sign * 3))
            self.assertEqual(queen_start((40, 50), sign, "front"), (40, 50 - sign * 4))
            self.assertEqual(queen_start((40, 50), sign, "reserve"), (40, 50 - sign * 13))
