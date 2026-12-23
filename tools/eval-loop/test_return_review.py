import unittest
from copy import deepcopy

from return_review import analyze


def frame(tick, *, x=0, cooldown=0, target=None, commands=None):
    return {
        "tick": tick,
        "commands": commands or [],
        "units": [
            [1, False, 105, x, 0, 30, cooldown, target],
            [2, False, 105, 1, 1, 35, 0, None],
            [3, True, 84, 1, 0, 35, 0, None],
        ],
    }


def command(ability, target=None, code=1):
    return {
        "ability": ability,
        "target": target,
        "source": 2,
        "tags": [1],
        "code": code,
        "action": "Point { x: 2.2, y: 0.0 }" if ability == 16 else "Attack",
    }


def match(frames):
    return {"end_tick": frames[-1]["tick"], "study": {"frames": frames}}


class ReturnReviewTests(unittest.TestCase):
    def test_interrupted_move_and_accepted_return_attack(self):
        base = match([frame(0), frame(4, target=3), frame(8, cooldown=8, target=3)])
        candidate = match(
            [
                frame(0, cooldown=6, commands=[command(16)]),
                frame(4, x=0.7, cooldown=2, commands=[command(23, 3)]),
                frame(8, x=0.7, cooldown=7, target=3),
            ]
        )
        result = analyze(base, candidate)
        step = result["moves"][0]["candidate"]
        self.assertEqual(step["next_accepted_command"]["distance_to_endpoint"], 1.5)
        self.assertEqual(step["first_accepted_attack"]["tick"], 4)
        self.assertEqual(
            step["first_observed_enemy_target"]["earlier_accepted_attack_loop"], 4
        )
        self.assertEqual(step["first_observed_cooldown_reset"]["tick"], 8)
        self.assertEqual(step["start"]["nearby_same_kind_allies"], 1)
        self.assertEqual(result["totals"]["next_command_before_endpoint"], 1)

    def test_observed_target_can_appear_without_an_accepted_attack(self):
        candidate = match(
            [
                frame(0, cooldown=5, commands=[command(16)]),
                frame(4, x=2.2, cooldown=1, commands=[command(23, 3, code=9)]),
                frame(8, x=1.4, target=3),
                frame(12, x=1.4, cooldown=8, target=3),
            ]
        )
        result = analyze(deepcopy(candidate), candidate)
        step = result["moves"][0]["candidate"]
        self.assertEqual(step["closest_endpoint_before_next_command"]["distance"], 0)
        self.assertIsNone(
            step["first_observed_enemy_target"]["earlier_accepted_attack_loop"]
        )
        self.assertNotIn("first_accepted_attack", step)
        self.assertEqual(step["first_observed_cooldown_reset"]["tick"], 12)

    def test_follow_up_does_not_interrupt_a_primary_move(self):
        candidate = match(
            [
                frame(
                    0,
                    cooldown=9,
                    commands=[
                        dict(command(16), action="", point=[2.2, 0], queue=False)
                    ],
                ),
                frame(
                    4,
                    x=0.7,
                    cooldown=5,
                    commands=[
                        dict(command(23, 3), action="UnitCommand { queue: true }")
                    ],
                ),
                frame(8, x=1.4, cooldown=1, commands=[dict(command(16), queue=True)]),
                frame(12, x=2.2, cooldown=0),
            ]
        )
        result = analyze(candidate, candidate)
        self.assertEqual(len(result["moves"]), 1)
        observation = result["moves"][0]["candidate"]
        self.assertNotIn("next_accepted_command", observation)
        self.assertEqual(
            observation["closest_endpoint_before_next_command"]["distance"], 0
        )

    def test_ignores_unaccepted_moves_and_moves_at_zero_cooldown(self):
        candidate = match(
            [
                frame(0, commands=[command(16)]),
                frame(4, cooldown=5, commands=[command(16, code=9)]),
                frame(8, cooldown=2),
            ]
        )
        self.assertEqual(analyze(candidate, candidate)["moves"], [])
