import unittest

from rush_breach import summarize, wave


class RushBreachTest(unittest.TestCase):
    def test_spawn_and_worker_replacements(self):
        def drone(tag):
            return [tag, False, 104, 0, 0, 40]

        units = [drone(1), drone(2)]
        attackers = [[k, True, 105, 0, 0, 35] for k in range(3, 13)]
        report = {
            "rush_goal": True,
            "siege": {"waves": [wave(3120)], "home": [1, 2]},
            "study": {
                "frames": [
                    {"tick": 3120, "units": units},
                    {"tick": 3124, "units": units + attackers},
                    {"tick": 4420, "units": [drone(2), drone(13)]},
                ]
            },
            "end_tick": 4420,
            "rush": {"exit": None},
            "checkpoints": [{"tick": 4400, "bases": [{"assigned": 1}]}],
            "score": {"lost_minerals": {"economy": 50}, "collected_minerals": 1100},
        }
        row = summarize(report, 3120)
        self.assertEqual(row["workers_seen_at_end"], 2)
        self.assertEqual(row["original_workers_seen_at_end"], 1)
        self.assertEqual(row["assigned_miners"], 1)
        self.assertIsNone(row["launch"])
        report["study"]["frames"][1]["units"].pop()
        with self.assertRaisesRegex(ValueError, "attackers"):
            summarize(report, 3120)
