import unittest

from maxout_workers import worker_idle


def frame(tick, **overrides):
    return {
        "tick": tick,
        "completed_halls": 3,
        "idle_halls": 2,
        "worker_slots": 2,
        "worker_orders": 0,
        "workers_wanted": 22,
        "workers_committed": 20,
        "minerals": 100,
        "free_supply_halves": 4,
        **overrides,
    }


class WorkerIdleTest(unittest.TestCase):
    def test_funding_starts_goal_and_cutoff(self):
        result = worker_idle(
            {
                "race": "Protoss",
                "checkpoints": [
                    frame(0, minerals=50),
                    frame(4, worker_orders=1),
                    frame(8, worker_orders=1, workers_committed=21),
                    frame(12, worker_orders=1, free_supply_halves=1),
                    frame(16, worker_orders=1, workers_committed=22),
                    frame(20, worker_orders=1),
                    frame(24, worker_orders=1),
                ],
            },
            20,
        )
        self.assertEqual(result["completed_hall_loops"], 60)
        self.assertEqual(result["order_occupied_hall_loops"], 20)
        self.assertEqual(result["worker_start_hall_loops"], 4)
        self.assertEqual(result["idle_hall_loops"], 36)
        self.assertEqual(result["below_target_hall_loops"], 48)
        self.assertEqual(result["gross_funded_at_target_idle_hall_loops"], 8)
        self.assertEqual(result["below_target_open_idle_hall_loops"], 28)
        self.assertEqual(result["gross_funded_below_target_idle_hall_loops"], 12)
        self.assertEqual(
            result["longest_gross_funded_below_target_gap"],
            {"start": 4, "end": 12, "hall_loops": 12},
        )

    def test_orderless_hall_can_be_unavailable(self):
        result = worker_idle(
            {
                "race": "Terran",
                "checkpoints": [frame(0, worker_slots=1), frame(4)],
            },
            4,
        )
        self.assertEqual(result["idle_hall_loops"], 8)
        self.assertEqual(result["open_idle_hall_loops"], 4)
        self.assertEqual(result["gross_funded_below_target_idle_hall_loops"], 4)

    def test_missing_checkpoints_and_invalid_counts(self):
        with self.assertRaisesRegex(ValueError, "complete four-loop checkpoints"):
            worker_idle({"race": "Terran", "checkpoints": [frame(0), frame(8)]}, 8)
        with self.assertRaisesRegex(ValueError, "inconsistent worker queue"):
            worker_idle(
                {
                    "race": "Terran",
                    "checkpoints": [frame(0), frame(4, worker_orders=3)],
                },
                4,
            )

    def test_zerg_is_ineligible(self):
        self.assertIsNone(worker_idle({"race": "Zerg"}, 4))
