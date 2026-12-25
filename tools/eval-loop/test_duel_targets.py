import unittest
from types import SimpleNamespace

from duel_targets import choices, impacts, in_range


def unit(kind, x, hp=40, flying=False):
    return SimpleNamespace(
        unit_type=kind,
        pos=SimpleNamespace(x=x, y=0),
        health=hp,
        shield=0,
        is_flying=flying,
        radius=0.5,
        display_type=1,
        cloak=0,
        orders=[],
        weapon_cooldown=0,
    )


class TargetChoicesTest(unittest.TestCase):
    def test_options_are_local_to_actor_and_precede_assignment(self):
        actors = {1: unit(48, 0), 2: unit(48, -2)}
        enemies = {3: unit(9, 6), 4: unit(105, 3), 5: unit(9, 5, 7)}

        def score():
            return list(choices(actors, enemies, [(1, 4), (2, 4)], {48: 5}, 9, 105))

        (row,) = score()
        self.assertEqual(
            (row["actor"], row["chosen"], row["lowest_threat_health"]), (1, 105, 7)
        )
        enemies[3].display_type = 2
        enemies[5].is_flying = True
        self.assertEqual(score(), [])
        self.assertFalse(in_range(unit(32, 2), enemies[4], 13))

    def test_multiple_deaths_never_double_count_observed_health_loss(self):
        prior = {
            1: unit(48, 0),
            2: unit(48, 1),
            3: unit(48, 1),
            4: unit(48, 9),
            5: unit(54, 0, flying=True),
        }
        current = {1: unit(48, 0, 31)}
        enemies = {6: unit(9, 1), 7: unit(9, 2)}
        self.assertIsNone(impacts(prior, current, enemies, {2}, 9, 2.2))
        hit = impacts(prior, current, enemies, {2, 6, 7}, 9, 2.2)
        self.assertEqual(
            hit, {"deaths": 2, "nearby": 3, "missing": 1, "injured": 2, "loss": 49}
        )
