import unittest

from blocked_expansion import third


class ThirdBase(unittest.TestCase):
    def test_wait_for_completion_and_workers_on_the_right_hall(self):
        sites = [
            (0, 1, "Hatchery", 20, 20, 0, None, 1),
            (4, 2, "Hatchery", 30, 30, 10, None, 4),
            (8, 1, "Hatchery", 40, 40, 16, None, 2),
            (24, 1, "Hatchery", 50, 50, 40, 64, 3),
        ]

        def sample(t, idx=3, moving=0):
            return {
                "tick": t,
                "bases": [
                    {
                        "base": (1 << 32) + (idx << 18) + 1,
                        "assigned": 2,
                        "in_transit": moving,
                    }
                ],
            }

        checkpoints = [
            sample(32),
            sample(40, 2),
            sample(44, moving=2),
            sample(56, moving=1),
            sample(64),
        ]
        self.assertIsNone(third(sites, checkpoints, 1, 20))
        self.assertIsNone(third(sites, checkpoints, 1, 32)["completed"])
        self.assertIsNone(third(sites, checkpoints, 1, 52)["first_local_workers"])
        self.assertEqual(third(sites, checkpoints, 1, 60)["first_local_workers"], 56)
        self.assertIsNone(third(sites, [sample(64)], 1, 72)["first_local_workers"])
