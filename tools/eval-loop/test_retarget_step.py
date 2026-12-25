import unittest
from unittest.mock import patch

from retarget_step import review, step_order


class RetargetTest(unittest.TestCase):
    def test_step_is_relative_to_nearest_enemy_and_resumes_after_reload(self):
        choice = {"risk": 1, "tick": 16}
        for cooldown, delay in [(8, 4), (15, 8)]:
            row = {
                "foes": [3, 4],
                "frames": {
                    "16": {
                        "1": [30, cooldown, 5, 4],
                        "3": [20, 1, 5, 7],
                        "4": [10, 1, 3, 4],
                    }
                },
            }
            act = step_order(row, choice, 0.75)
            orders = []
            for t in range(12, 36, 4):
                act(t, {1}, orders)
                self.assertEqual(len(orders), int(t >= 16) + int(t >= 16 + delay))
            self.assertEqual(
                [(o["ability"], o["x"], o["y"]) for o in orders],
                [(16, 5.75, 4), (23, 5, 4)],
            )
            act(16 + delay, set(), orders)
            self.assertEqual(len(orders), 2)

    @patch("retarget_step.score", return_value={})
    def test_only_counts_switches_while_actor_alive(self, _):
        row = {
            "line": [1, 2],
            "reserve": [3],
            "frames": {
                "16": {"1": [40, 8, 0, 0]},
                "20": {"1": [35, 4, 0, 0.5]},
                "24": {"1": [35, 12, 0, 0.5]},
                "28": {},
            },
        }
        trace = {
            16: {7: 1, 8: 1, 9: 2},
            20: {7: 2, 8: 0, 9: 3},
            24: {7: 3, 8: 1},
            28: {8: 3},
        }
        report = review(row, {"risk": 1, "tick": 16}, trace)
        self.assertEqual(report["initial_attackers"], [7, 8])
        self.assertEqual(report["switched"], [7])
        self.assertEqual(report["next_shot"], 8)
