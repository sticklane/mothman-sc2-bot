import unittest

from natural_defense import ANCHOR, rollup


class DefenseTest(unittest.TestCase):
    def setUp(self):
        self.case = dict(id="natural", max_loops=320,
                         p1_units=[("nexus", 1, 0, 0), ("warp-gate", 1, 2, 3), ("immortal", 2, -1, 4)],
                         p2_units=[("marine", 2, 6, 6)])
        self.row = dict(formation_check=dict(center=list(ANCHOR), displaced=[]),
                        p1_start_xy=[141.5, 38.5], end_reason="max_loops", start_loop=40, end_loop=360,
                        p1_start_types={"nexus": 1, "warp-gate": 1, "immortal": 2},
                        p2_start_types={"marine": 2}, p1_end_types={"warp-gate": 1, "immortal": 1},
                        p2_end_types={"marine": 1})

    def test_score_keeps_the_objective_and_trade_separate(self):
        result = rollup(self.row, self.case)
        self.assertEqual(result["score"], 35)
        self.assertIsNone(result["accepted_orders"])
        observed = rollup(dict(self.row, p1_ability_accepted={"76": 1}), self.case)
        self.assertEqual(observed["accepted_orders"]["guardian_shield"], 1)
        self.assertEqual(observed["accepted_orders"]["storm"], 0)
        self.assertFalse(result["nexus_alive"])
        self.assertTrue(result["gate_alive"])
        self.assertEqual(result["defender_value_retained"], 0.5)
        self.assertEqual(result["attacker_value_removed"], 0.5)

    def test_early_elimination_counts_but_incomplete_captures_do_not(self):
        self.assertEqual(rollup(dict(self.row, end_reason="ko_eliminated", p2_end_types={},
                                     end_loop=180), self.case)["attacker_value_removed"], 1)
        for changes in (dict(end_loop=359), dict(p1_start_xy=[0, 0]), dict(p2_start_types={}),
                        dict(formation_check=None), dict(win_type="invalid_setup"),
                        dict(formation_check=dict(center=[120, 59], displaced=[])),
                        dict(formation_check=dict(center=list(ANCHOR), displaced=[1]))):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                rollup(dict(self.row, **changes), self.case)
