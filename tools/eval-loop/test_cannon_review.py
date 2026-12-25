import unittest

from cannon_review import episodes, footprints


class CannonEvidence(unittest.TestCase):
    def test_credit_and_recycled_index(self):
        game = {
            "bases": {"1": ["P", 0, 0], "2": ["P", 100, 100]},
            "buildings": [
                [5, 1, "Pylon", 90, 91, None, 9, 17],
                [5, 1, "Pylon", 92, 91, None, 9, 18],
                [5, 1, "Gateway", 95, 91, None, 9, 19],
                [10, 1, "Pylon", 90, 91, None, 16, 17],
                [5, 1, "Pylon", 90, 94, 10, 22, 21],
                [5, 2, "Pylon", 10, 11, None, 9, 22],
            ],
        }
        events = footprints(
            game, 1, {(17, 9): 1, (18, 9): 1, (17, 16): 2, (21, 22): 1, (22, 9): 2}
        )
        self.assertEqual(
            episodes(events), [{"tick": 9, "count": 2, "buildings": {"Pylon": 2}}]
        )
        self.assertEqual(events[2]["cause"], "removed")
        self.assertEqual(events[3]["cause"], "enemy kill")
        self.assertEqual(events[4]["cause"], "removed")
