import unittest

from guard_orders import trace


def click(t, tags, target):
    return (
        t,
        set(tags),
        {"m_abil": {"m_abilLink": 45, "m_abilCmdIndex": 0}, "m_data": target},
    )


class GuardOrders(unittest.TestCase):
    def setUp(self):
        self.row = {
            "two_base_valid": True,
            "start_loop": 72,
            "end_loop": 100,
            "two_base_setup": {
                k: {"xy": [x, 0], "attackers": 1, "defenders": 1}
                for k, x in (("main", 0), ("natural", 24))
            },
        }
        self.births = {
            1: (1, (2, 0)),
            2: (1, (23, 0)),
            3: (2, (3, 0)),
            4: (2, (22, 0)),
        }
        self.point = {"TargetPoint": {"x": 4096, "y": 0}}

    def test_split_and_joint(self):
        events = [
            click(71, [1, 2], self.point),
            click(77, [1], self.point),
            click(77, [2], {"TargetUnit": {"m_tag": 4}}),
            click(78, [1, 2, 101], self.point),
            click(80, [1, 2], self.point),
        ]
        report = trace(self.row, self.births, {4: 80}, events)
        self.assertEqual(report["joint_orders"], 1)
        self.assertEqual(report["simultaneous"], [5])
        self.assertEqual(report["clear"], {"main": None, "natural": 8})
        self.assertEqual(report["orders"][-1]["tags"], [1, 2])

    def test_live_until_end(self):
        report = trace(self.row, self.births, {}, [click(100, [2], self.point)])
        self.assertEqual(report["orders"][0]["target_line"], "main")
        self.assertIsNone(report["first_local"]["natural"])
        self.assertEqual(report["simultaneous"], [])

    def test_enemy_clicks_do_not_count_as_guard_orders(self):
        events = [
            click(76, [3], self.point),
            click(77, [1], {"TargetUnit": {"m_tag": 3}}),
        ]
        report = trace(self.row, self.births, {}, events)
        self.assertEqual([o["tags"] for o in report["orders"]], [[1]])
        self.assertEqual(report["first_local"]["main"], 5)

    def test_mismatched_births(self):
        del self.births[3]
        with self.assertRaisesRegex(ValueError, "spawns"):
            trace(self.row, self.births, {}, [])
