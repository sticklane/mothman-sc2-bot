import unittest
from unittest.mock import patch

import worker_exits as exits


def worker(hp, x=0, order=23):
    return hp, (x, 0), order


def command(ability, result=1):
    return {"units": [7], "ability": ability, "result": result}


class WorkerExitTest(unittest.TestCase):
    def test_first_accepted_order_after_damage(self):
        frames = iter(
            [
                (0, {7: worker(40)}),
                (4, {7: worker(35)}),
                (8, {7: worker(30)}),
                (12, {7: worker(25)}),
                (28, {7: worker(20, 2, 298), 8: worker(40)}),
            ]
        )
        report = exits.trace(
            frames, {"4": [command(16, 9)], "8": [command(3666)], "12": [command(23)]}
        )
        self.assertEqual(report["alive"], 1)
        self.assertEqual(report["harvesting"], 1)
        (row,) = report["first_damage"]
        self.assertEqual((row["hit"], row["issued"], row["response"]), (4, 8, "gather"))
        self.assertEqual(row["next_command"], [12, 23])
        self.assertEqual(row["observed_order"], 298)
        self.assertEqual(row["displacement"], 2)

    def test_loss_during_walk_is_not_zero_movement(self):
        frames = iter([(0, {7: worker(40)}), (4, {7: worker(20)}), (24, {})])
        report = exits.trace(frames, {"4": [command(16)]})
        (row,) = report["first_damage"]
        self.assertEqual(row["lost"], 24)
        self.assertFalse(row["alive"])
        self.assertNotIn("displacement", row)

    def test_late_or_incomplete_response(self):
        for end, expected in ((12, "incomplete"), (32, "none")):
            frames = iter(
                [(0, {7: worker(40)}), (4, {7: worker(20)}), (end, {7: worker(20)})]
            )
            report = exits.trace(frames, {"32": [command(16)]})
            self.assertEqual(report["first_damage"][0]["response"], expected)

    @patch("worker_exits.review")
    def test_opposite_start_and_missing_seed_are_not_pairs(self, review):
        run = {"map": "A", "engine": "SC2", "opponent_mode": "dummy"}
        row = {
            "p1_start_xy": [1, 2],
            "p1_start_types": {"probe": 12},
            "p2_start_types": {"zergling": 18},
            "allow_macro": False,
            "pass_net_econ_min": 540,
        }
        a = (run, None, row)
        b = (run, None, dict(row, p1_start_xy=[2, 1]))
        result = exits.compare({("d", 1): a, ("d", 2): a}, {("d", 1): b})
        self.assertEqual(result["pairs"], [])
        self.assertEqual(len(result["skipped"]), 2)
        review.assert_not_called()
