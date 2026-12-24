import unittest

from rebuild_drill import CONTACT, recovery, scenario


class RebuildTest(unittest.TestCase):
    def test_pressure_changes_only_after_the_common_opening(self):
        quiet = scenario("safe")["front"]
        for name, kind, count in [
            ("pair", 79, 2),
            ("fleet", 79, 4),
            ("patrol", 74, 2),
            ("ground", 74, 8),
        ]:
            front = scenario(name)["front"]
            self.assertEqual(front[:-1], quiet)
            self.assertEqual(
                (front[-1]["kind"], front[-1]["count"], front[-1]["tick"]),
                (kind, count, CONTACT),
            )

    def test_loss_requires_a_local_predecessor_and_an_actual_failure(self):
        game = {
            "kills": [(8, 1, "Probe"), (12, 2, "Probe")],
            "buildings": [
                [0, 1, "Gateway", 4, 4, 2, 10],
                [11, 1, "Gateway", 10, 4, None, 13],
                [14, 1, "Gateway", 4, 4, None, 16],
                [15, 1, "Gateway", 28, 4, None, 17],
                [15, 1, "Pylon", 4, 4, None, 18],
                [19, 1, "Gateway", 4, 5, 21, None],
                [24, 1, "Gateway", 4, 5, None, None],
                [12, 2, "Gateway", 4, 4, None, 13],
            ],
        }
        result = recovery(game, 1, 8)
        self.assertEqual(result["losses"], {"Probe": 1})
        self.assertEqual(result["standing"], {"Gateway": 1})
        self.assertEqual(result["failures"], 4)
        self.assertEqual(result["repeated_failures"], 2)
        self.assertEqual(
            [a["previous_loss"] for a in result["attempts"]],
            [10, 13, None, None, 16, 16],
        )
