import unittest

from guard_orders import resume_evidence, trace
from replay_commands import COMMAND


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

    def test_pair_live_worker_with_replay_selection_only_during_resume(self):
        def pause(t, drop):
            return {
                "tag": 2**32 + 7,
                "next_ability": 16,
                "last_idle_loop": t,
                "next_loop": t + 4,
                "exit_hp_drop": drop,
            }

        pauses = [pause(0, 2), pause(4, 3), pause(8, 4), pause(12, 0)]
        pauses.append({"tag": 8, "next_ability": None})
        self.row["two_base"] = {
            "main": {"pauses_after_move": pauses},
            "natural": {"pauses_after_move": []},
        }
        events = [
            {"_event": COMMAND, "_gameloop": tick, "_userid": {"m_userId": user}}
            for tick, user in [(76, 0), (77, 1), (81, 0), (86, 0)]
        ]
        move = {"m_abil": {"m_abilLink": 42, "m_abilCmdIndex": 0}, "m_data": self.point}
        orders = [(76, {7}, move), (81, {8}, move), (86, {7}, move)]
        report = resume_evidence(self.row, events, 0, orders, {7: 100})
        self.assertEqual(
            report["main"]["with_hp_drop"],
            {"selected_move": 1, "other_or_unknown": 1, "no_command": 1},
        )
        self.assertEqual(report["main"]["without_hp_drop"], {"selected_move": 1})
        self.assertFalse(report["natural"]["with_hp_drop"])
        self.assertEqual(
            report["main"]["damaged_workers"],
            [
                {
                    "tag": 7,
                    "resume_loop": 4,
                    "evidence": "selected_move",
                    "killed_loop": 28,
                }
            ],
        )
        for death in (76, 101, None):
            report = resume_evidence(self.row, events, 0, orders, {7: death})
            self.assertIsNone(report["main"]["damaged_workers"][0]["killed_loop"])
        pauses.append({"tag": 7, "next_ability": None})
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            resume_evidence(self.row, events, 0, orders, {7: 100})

    def test_missing_pause_data_and_invalid_times(self):
        self.row["two_base"] = {"main": {}}
        self.assertIsNone(resume_evidence(self.row, [], 0, [], {}))
        self.row["two_base"]["main"]["pauses_after_move"] = [
            {
                "tag": 4,
                "next_ability": 16,
                "last_idle_loop": 27,
                "next_loop": 31,
                "exit_hp_drop": 0,
            }
        ]
        with self.assertRaisesRegex(ValueError, "interval"):
            resume_evidence(self.row, [], 0, [], {})
