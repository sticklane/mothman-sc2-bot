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
