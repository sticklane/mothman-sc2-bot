import unittest

from group_orders import inspect
from production_commands import Tracker
from test_production_commands import event, move, select


class GroupOrdersTests(unittest.TestCase):
    def setUp(self):
        self.a, self.b = Tracker(1), Tracker(2)
        for tag, name in enumerate(
            ["Zergling", "Zergling", "Queen", "Reaper", "Drone"], 1
        ):
            self.a.history[tag].append((0, 2 if tag == 4 else 1, name))
        self.b.history = self.a.history
        self.a.enemy_kills = {1: 30, 2: 40, 5: 35}
        self.b.enemy_kills = {4: 35}

    def report(self, events, build=75689, end=40):
        return inspect(events, 1, self.a, self.b, build, "Zergling", 20, end, 40)

    def test_last_known_command_and_mixed_group(self):
        attack = event(
            "SCmdEvent",
            20,
            m_abil={"m_abilLink": 45, "m_abilCmdIndex": 0},
            m_data={"TargetUnit": {"m_tag": 4}},
        )
        r = self.report([select(20, [1, 2, 3]), attack, select(22, [1]), move(22)])
        self.assertEqual(r["orders"][0]["target_type"], "Reaper")
        self.assertEqual(r["orders"][0]["selected"], 3)
        self.assertEqual(r["peak_group"], {"Attack unit": 2, "Move point": 1})
        self.assertEqual(r["losses"], {"Drone": 1, "Zergling": 2})
        self.assertEqual(r["kills"], {"Reaper": 1})
        self.assertEqual([d["prior_order"] for d in r["deaths"]], [1, 0])
        self.assertEqual([d["age_loops"] for d in r["deaths"]], [8, 20])

    def test_unknown_selection_and_window(self):
        r = self.report(
            [
                select(15, [1]),
                move(15),
                select(21, [1], {"Mask": [True]}),
                move(21),
                select(30, [1]),
                move(30),
            ],
            end=30,
        )
        self.assertEqual(r["losses_by_prior_order"], {"unknown": 1})
        self.assertEqual(r["kills"], {})
        self.assertEqual(len(r["orders"]), 1)
        with self.assertRaises(ValueError):
            self.report([], end=41)

    def test_unmapped_patch_and_repeated_point(self):
        repeat = event("SCmdUpdateTargetPointEvent", 21, m_target={"x": 0, "y": 4096})
        r = self.report(
            [select(20, [1]), move(20), select(21, [2]), repeat], build=92440
        )
        self.assertEqual(r["losses_by_prior_order"], {"42:0 point": 2})
        self.assertEqual(r["orders"][1]["tags"], [2])

    def test_morph_and_illusion(self):
        self.a.history[1].extend([(23, 1, "BanelingCocoon"), (27, 1, "Zergling")])
        self.a.illusions.add(2)
        r = self.report([select(20, [1, 2]), move(20)])
        self.assertEqual(r["losses_by_prior_order"], {"unknown": 1})
        self.assertEqual(r["orders"][0]["tags"], [1])
