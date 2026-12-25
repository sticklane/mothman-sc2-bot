import unittest
from types import SimpleNamespace

from duel_targets import choices, impacts, in_range, trace_orders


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
    def test_split_prior_and_target_deaths_from_firing_signal(self):
        actor = unit(48, 0)
        actor.weapon_cooldown = 5
        actor.orders = [SimpleNamespace(ability_id=23, target_unit_tag=2)]
        fired = unit(48, 0)
        fired.weapon_cooldown = 11
        frames = {4: {1: actor}, 8: {1: unit(48, 0)}, 12: {1: fired}}
        contacts = {4: {2: unit(105, 3), 3: unit(105, 4)}, 8: {2: unit(105, 3)}}
        first, second = trace_orders(
            frames,
            contacts,
            {4: set(), 8: {3}, 12: {2}},
            {(4, 1, 3), (8, 1, 2)},
            {48: 5},
            4,
        )
        self.assertEqual(first["prior"], "switch target")
        self.assertEqual(first["prior_target"], 2)
        self.assertTrue(first["prior_in_ground_range"])
        self.assertEqual(first["other_ground_targets"], 1)
        self.assertTrue(first["first"])
        self.assertFalse(second["first"])
        self.assertEqual(first["death_after_loops"], 4)
        self.assertEqual(first["after_loops"], 8)
        self.assertEqual(second["after_loops"], second["death_after_loops"])

    def test_order_visibility_and_incomplete_death_watch(self):
        actor = unit(48, 0)
        hidden = unit(105, 3)
        hidden.display_type = 2
        (row,) = trace_orders(
            {4: {1: actor}},
            {4: {2: hidden}},
            {4: set(), 12: {2}},
            {(4, 1, 2)},
            {48: 5},
            4,
        )
        self.assertIsNone(row["in_ground_range"])
        self.assertIsNone(row["chosen"])
        self.assertIsNone(row["health"])
        self.assertEqual(row["evidence"], "incomplete")
        self.assertIsNone(row["death_after_loops"])
        self.assertEqual(row["death_watch_loops"], 0)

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
