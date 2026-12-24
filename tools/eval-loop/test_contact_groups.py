import unittest
from types import SimpleNamespace as Record

from contact_groups import groups, ready_in


def fighter(tag, x, side=1, air=False):
    return Record(
        tag=tag,
        pos=Record(x=x, y=0),
        alliance=side,
        is_flying=air,
        radius=0.5,
        unit_type=7,
        health=40,
        display_type=1,
        build_progress=1,
        is_hallucination=False,
        weapon_cooldown=0,
    )


class Contacts(unittest.TestCase):
    def setUp(self):
        self.ground = Record(movement_speed=4, weapons=[Record(type=1, range=3)])

    def test_range_reload_and_target_domain(self):
        a, b = fighter(1, 0), fighter(2, 8, 4)
        self.assertEqual(ready_in(a, b, self.ground), 16)
        a.weapon_cooldown = 18.3
        self.assertEqual(ready_in(a, b, self.ground), 19)
        self.ground.movement_speed = 0
        self.assertEqual(ready_in(a, b, self.ground), float("inf"))
        b.pos.x = 2
        b.is_flying = True
        self.assertEqual(ready_in(a, b, self.ground), float("inf"))
        self.assertEqual(
            groups([a, b], {7: self.ground}, 0),
            [{"ours": [1], "theirs": [2], "ready": [2]}],
        )

    def test_parallel_groups_join_when_reinforcements_can_reach_both(self):
        troops = [fighter(1, 0), fighter(2, 4, 4), fighter(3, 12), fighter(4, 16, 4)]
        extra = [fighter(5, 12, 4), fighter(6, 3, 4), fighter(7, 2, 4)]
        extra[0].display_type = 2
        extra[1].is_hallucination = True
        extra[2].unit_type = 84
        types = {7: self.ground, 84: self.ground}
        self.assertEqual(len(groups(troops, types, 15)), 2)
        combined = groups(reversed(troops + extra), types, 16)
        self.assertEqual(
            combined, [{"ours": [1, 3], "theirs": [2, 4], "ready": [1, 2, 3, 4]}]
        )
        self.assertEqual(groups([], types, 0), [])
        with self.assertRaises(ValueError):
            groups(troops, types, -1)
