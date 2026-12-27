import unittest
from copy import deepcopy
from pathlib import Path
from types import SimpleNamespace as Obj
from unittest.mock import patch

from micro_sparring import priorities
from worker_feedback import added_walk, fit, preference, same_layout, walk


def actions(*orders):
    return {
        "action": {"actions": [{"action_raw": {"unit_command": o}} for o in orders]}
    }


def command():
    return {"ability_id": 3666, "unit_tags": ["7"], "target_unit_tag": "9"}


class WorkerFeedbackTest(unittest.TestCase):
    def test_only_the_extra_immediate_walk_can_change(self):
        order = command()
        delta = {"recorded": actions(), "alternate": actions(order)}
        self.assertEqual(added_walk(delta, False), ({7}, 9))
        self.assertIsNone(added_walk(delta, True))
        order["queue_command"] = True
        self.assertIsNone(added_walk(delta, False))
        order["queue_command"] = False
        attack = {"ability_id": 23, "unit_tags": ["7"]}
        delta.update(recorded=actions(attack), alternate=actions(attack, order))
        self.assertIsNone(added_walk(delta, False))
        attack["unit_tags"] = ["8"]
        self.assertEqual(added_walk(delta, False), ({7}, 9))
        delta["recorded"] = actions(dict(attack, ability_id=16))
        self.assertIsNone(added_walk(delta, False))

    def test_only_a_new_order_that_took_effect_at_the_other_base(self):
        run = {
            "start_loop": 12,
            "end_loop": 32,
            "p1_start_tags": [7],
            "two_base_setup": {
                "main": {"xy": [0, 0], "mining_line": {"patches": 1}},
                "natural": {"xy": [25, 0], "mining_line": {"patches": 1}},
            },
        }
        game = {"wire_ticks": [12, 16, 20]}
        change = {"tick": 16, "recorded": actions(command()), "alternate": actions()}
        report = {"runs": [{}, {"first_difference": change}]}
        sent = {
            "16": [
                {
                    "result": 1,
                    "ability": 3666,
                    "target": 9,
                    "queued": False,
                    "units": [7],
                }
            ]
        }
        worker = Obj(
            tag=7,
            alliance=1,
            unit_type=84,
            pos=Obj(x=25, y=0),
            orders=[Obj(target_unit_tag=8)],
        )
        mineral = Obj(tag=9, alliance=3, mineral_contents=1500, pos=Obj(x=3, y=0))
        local = Obj(tag=8, alliance=3, mineral_contents=1500, pos=Obj(x=28, y=0))
        active = Obj(target_unit_tag=9)

        def observe(_, t):
            units = (
                [Obj(tag=7, orders=[active])] if t == 20 else [worker, mineral, local]
            )
            return Obj(raw_data=Obj(units=units))

        with (
            patch(
                "worker_feedback.capture_games",
                return_value=[(None, run, game, Path("."))],
            ),
            patch("worker_feedback.observation", observe),
            patch("worker_feedback.load", return_value=sent),
        ):
            self.assertEqual(
                walk(None, report, True),
                {
                    "origin": "natural",
                    "offset": 4,
                    "workers": 1,
                    "recipients": [(84, 25, 0)],
                    "patch": [3, 0],
                },
            )
            active.target_unit_tag = 10
            self.assertIsNone(walk(None, report, True))
            active.target_unit_tag = 9
            sent["16"][0]["result"] = 2
            self.assertIsNone(walk(None, report, True))
            sent["16"][0]["result"] = 1
            worker.orders = []
            self.assertIsNone(walk(None, report, True))
            worker.orders = [Obj(target_unit_tag=8)]
            mineral.pos.x = 20
            self.assertIsNone(walk(None, report, True))

    def test_earlier_walk_must_help_workers_and_the_team(self):
        first = {"natural": {"dead": 5}, "main": {"dead": 0}}
        second = {"natural": {"dead": 2}, "main": {"dead": 1}}
        self.assertEqual(preference([first, second], [1, 3], "natural"), "earlier")
        self.assertEqual(preference([second, first], [3, 1], "natural"), "original")
        self.assertIsNone(preference([first, second], [3, 1], "natural"))
        second["main"]["dead"] = 4
        self.assertIsNone(preference([first, second], [1, 3], "natural"))

    def test_next_drill_uses_the_origin_even_when_the_new_policy_wins(self):
        case = {
            "id": "d",
            "origin_match_id": "a",
            "our_race": "Protoss",
            "enemy_race": "Zerg",
            "p1_units": [["immortal"]],
            "p2_units": [["roach"]],
            "p1_natural_units": [["zealot"]],
            "p2_natural_units": [["zergling"]],
        }
        pair = {
            "case": "d",
            "origin": "a",
            "scores": [30, 80],
            "worker_front": "natural",
            "preference": "earlier",
        }
        history = [({"scenarios": [case]}, {"pairs": [pair]})]
        seen, goals = priorities(history, {"a": "train"})
        self.assertEqual(seen, {"a"})
        self.assertEqual(
            goals["PvZ"], (50, "d", {(2, "zealot"), (3, "zergling")}, "natural")
        )
        with self.assertRaises(ValueError):
            priorities(history, {"a": "test"})

    def test_matching_spawns_alone_do_not_establish_the_same_release(self):
        setup = {
            site: {
                "positions": [[73, 5, 5]],
                "miners": [[84, 2, 2]],
                "mining_line": {"all_mining": True, "patches": 8},
            }
            for site in ("main", "natural")
        }
        a = {"category": "runby-defense", "two_base_setup": setup}
        b = deepcopy(a)
        self.assertTrue(same_layout(a, b))
        b["two_base_setup"]["natural"]["positions"][0][1] += 1
        self.assertFalse(same_layout(a, b))
        self.assertFalse(same_layout({}, {}))

    def test_repeats_cannot_outvote_a_distinct_origin(self):
        a = {"origin": "a", "preference": "earlier"}
        b = {"origin": "b", "preference": "original"}
        self.assertEqual(fit([a, a, b, {"skip": "tie"}])["choice"], "original")
        self.assertEqual(fit([a])["choice"], "earlier")
        self.assertEqual(fit([])["choice"], "original")
