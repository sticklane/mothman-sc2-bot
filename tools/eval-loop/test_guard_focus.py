import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from guard_focus import attacks, compare, replay_orders


class GuardFocusTest(unittest.TestCase):
    def test_actor_target_tick(self):
        commands = [
            (10, 23, 1, [1, 2, 3], 9),
            (10, 3674, 1, [1], 9),
            (11, 23, 1, [1], [2, 3]),
            (11, 23, 1, [2], 9),
            (12, 23, 2, [2], 9),
            (12, 16, 1, [1], 9),
        ]
        self.assertEqual(
            attacks(commands, {1, 2}), {(10, 1, 9), (10, 2, 9), (11, 2, 9)}
        )

    def test_first_changed_assignment(self):
        actor = SimpleNamespace(
            unit_type=105,
            weapon_cooldown=4,
            orders=[SimpleNamespace(target_unit_tag=9)],
        )
        frames = {10: {1: actor}, 11: {1: actor}}
        actual = {(10, 1, 9)}
        result = compare(frames, actual, actual | {(11, 1, 9)}, {(10, 1, 8)})
        self.assertEqual(
            [result[k] for k in ("reproduced", "unrecorded", "removed", "added")],
            [1, 1, 2, 1],
        )
        self.assertEqual(
            [(r["target"], r["added"], r["recorded"]) for r in result["first_change"]],
            [(8, True, False), (9, False, True)],
        )
        self.assertFalse(compare(frames, actual, actual, actual)["first_change"])

    @patch("guard_focus.subprocess.run")
    def test_frame_and_tag_alignment(self, run):
        def play(stdout):
            run.return_value.stdout = stdout
            return replay_orders(Path("guards"), Path("wire"), {8: {1: None}})

        self.assertEqual(play('[{"units":[1],"ability":23,"target":2}]'), {(8, 1, 2)})
        for text in ("", "[]\n[]", '[{"units":[2],"ability":23,"target":1}]'):
            with self.assertRaises(ValueError):
                play(text)


class TransitionTest(unittest.TestCase):
    def actor(self, cooldown=0, target=7, kind=48):
        order = SimpleNamespace(
            ability_id=23,
            target_unit_tag=target,
            HasField=lambda field: field == "target_world_space_pos",
        )
        return SimpleNamespace(unit_type=kind, weapon_cooldown=cooldown, orders=[order])

    def test_recorded_changes_separate_reissues_and_interruptions(self):
        from guard_focus import transitions

        frames = {
            t: {1: self.actor(3 if t == 4 else 9), 2: self.actor(0, 0)}
            for t in (4, 8, 12, 16)
        }
        frames[4][1].orders.append(self.actor(target=0).orders[0])
        before = {(4, 1, 7), (4, 2, 9)}
        rows = transitions(
            frames, before | {(4, 3, 10)}, before | {(4, 4, 11)}, {(4, 1, 7)}, 4
        )
        self.assertEqual(len(rows), 2)
        same, removed = rows
        self.assertEqual(
            (same["prior"], same["reloading"], same["queued"], same["evidence"]),
            ("same target", True, True, "cooldown rose"),
        )
        self.assertEqual(
            (removed["prior"], removed["removed"], removed["evidence"]),
            ("attack move", True, "no reset"),
        )

    def test_incomplete_observation_cannot_imply_missed_shot(self):
        from guard_focus import follow

        frames = {0: {1: self.actor()}, 8: {1: self.actor(9)}}
        self.assertEqual(follow(frames, (0, 1, 8), 4)["evidence"], "incomplete")
        frames[4] = {1: self.actor(12, kind=105)}
        self.assertEqual(follow(frames, (0, 1, 8), 4)["evidence"], "incomplete")
        frames[4] = {1: self.actor()}
        result = follow(frames, (0, 1, 8), 4)
        self.assertEqual((result["prior"], result["after_loops"]), ("switch target", 8))

    def test_queued_move_can_advance_change_or_disappear(self):
        from guard_focus import queued_move

        actor = self.actor()
        move = SimpleNamespace(
            ability_id=16, HasField=lambda field: True, target_world_space_pos=(1, 2)
        )
        actor.orders.append(move)
        self.assertEqual(queued_move(actor, None), "incomplete")
        self.assertEqual(queued_move(actor, actor), "queued")
        following = self.actor()
        self.assertEqual(queued_move(actor, following), "absent")
        following.orders = [move]
        self.assertEqual(queued_move(actor, following), "active")
        following.orders = [
            SimpleNamespace(
                ability_id=16,
                HasField=lambda field: True,
                target_world_space_pos=(9, 2),
            )
        ]
        self.assertEqual(queued_move(actor, following), "absent")
