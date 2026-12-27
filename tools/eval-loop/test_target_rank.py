"""Selection, uncertainty and drill credit for direct unit clicks."""

import unittest
from collections import Counter
from importlib.util import find_spec
from unittest.mock import Mock

from target_feedback import first_shot, local_preferences, shots, switches
from target_samples import alternatives, samples

RANGES = {48: (5.0, 5.0), 105: (0.1, 0.0), 688: (6.0, 0.0)}
KINDS = {"marine": 48, "zergling": 105, "ravager": 688}


def game():
    def unit(side, name):
        return [side, 0, name, 0, 0, None, []]

    return {
        "sides": [(1, "TvZ"), (2, "ZvT")],
        "sha": "abc",
        "units": {1: unit(1, "Marine"), 2: unit(2, "Zergling"), 3: unit(2, "Ravager")},
        "positions": [
            [10, 1, 0, 0],
            [10, 2, 0, 3],
            [10, 3, 0, 5],
            [12, 1, 100, 100],
            [12, 2, 0, 0],
        ],
        "orders": [[12, 1, [1, 1], "target", 3, None, False, None]],
    }


def extract(g):
    return list(samples(g, "train", KINDS, RANGES, set(), Counter()))


class TargetSamples(unittest.TestCase):
    def test_group_one_vote_past_only_and_previous_click(self):
        g = game()
        g["orders"].insert(0, [11, 1, [1], "target", 2, None, False, None])
        g["orders"].insert(1, [11, 1, [1], "move", None, None, True, None])
        a, b = extract(g)
        self.assertEqual(a[6], 0)
        self.assertEqual(b[3:7], [10, 12, 2, 1])
        self.assertEqual(
            b[-1], [[105, 1, 3.0, 3.0, 0.0, 1.0], [688, 1, 5.0, 5.0, 1.0, 0.0]]
        )

    def test_reject_dead_morphed_and_missing_even_for_alternatives(self):
        for tag in (1, 2, 3):
            g = game()
            g["units"][tag][5] = 11
            self.assertEqual(extract(g), [])
            g = game()
            g["units"][tag][6] = [[11, "Ravager"]]
            self.assertEqual(extract(g), [])
            g = game()
            g["positions"] = [r for r in g["positions"] if r[1] != tag]
            self.assertEqual(extract(g), [])

    def test_never_fall_forward_or_use_stale_positions(self):
        for when in (10, 100):
            g = game()
            g["orders"][0][0] = when
            self.assertEqual(extract(g), [])

    def test_weapon_domain_minimum_and_support(self):
        ranges = RANGES | {32: (13.0, 0.0), 4: (7.0, 0.0), 10: (0.0, 5.0)}
        options = alternatives(
            [(32, (0, 0), None), (10, (0, 0), None)],
            {1: (4, (1, 0)), 2: (4, (5, 0)), 3: (105, (2, 0))},
            ranges,
            set(),
        )
        self.assertEqual(list(options), [1, 2])
        self.assertEqual(options[1][1], 1)
        self.assertEqual(options[2][1], 2)


def target(n):
    return {
        "action": {
            "actions": [
                {
                    "action_raw": {
                        "unit_command": {
                            "unit_tags": ["1"],
                            "ability_id": 23,
                            "target_unit_tag": str(n),
                        }
                    }
                }
            ]
        }
    }


class TargetFeedback(unittest.TestCase):
    def test_practice_needs_two_target_kinds_and_a_shooter_on_the_same_front(self):
        from micro_sparring import target_front

        forces = [[["roach"]], [["marine"]], [["zergling"]], [["marine"], ["marauder"]]]
        self.assertFalse(target_front(forces, {"roach"}))
        forces[2] = [["siege-tank"]]
        self.assertTrue(target_front(forces, {"siegetank"}))
        self.assertFalse(target_front(forces, {"siegetank"}, "main"))
        self.assertTrue(target_front(forces, {"siegetank"}, "natural"))

    def test_only_accepted_ready_reciprocal_switches_at_same_site(self):
        report = {
            "sha": "a",
            "start": 10,
            "runs": [
                {},
                {
                    "first_difference": {
                        "tick": 14,
                        "recorded": target(2),
                        "alternate": target(3),
                    }
                },
            ],
        }
        scene = {
            "two_base_setup": {"main": {"xy": [0, 0]}, "natural": {"xy": [50, 50]}}
        }
        row = {
            "sha": "a",
            "tick": 14,
            "matchup": "TvZ",
            "label": "target",
            "actor_tag": 1,
            "target_tag": 2,
            "inputs": [48, 105],
            "observation": {
                "actor": {"point": [0, 0], "weapon_cooldown": 0, "kind": 48},
                "enemies": [
                    {"point": [2, 0], "tag": 2, "kind": 105},
                    {"point": [5, 0], "tag": 3, "kind": 688},
                ],
            },
        }

        def votes():
            fired = Mock(weapon_cooldown=2, engaged_target_tag=2)
            return switches(
                report, scene, [row], RANGES, set(), [(4, {1: fired}, [])], []
            )

        a = votes()
        key = ("TvZ", 4, "main", 48, 105, 105, 688)
        b = {(*key[:-2], 688, 105): [a[key][0][::-1]]}
        rewards = [
            {"main": {"score": 9}, "natural": {"score": 0}},
            {"main": {"score": 9}, "natural": {"score": 1000}},
        ]
        self.assertEqual(list(local_preferences(a, b, rewards)), [])
        rewards[1]["main"]["score"] = 4
        self.assertEqual(list(local_preferences(a, a, rewards)), [])
        self.assertEqual(
            list(local_preferences(a, b, rewards)), [(key, 9, 4, a[key] * 2)]
        )
        row["target_tag"] = 3
        self.assertFalse(votes())
        row["target_tag"] = 2
        row["observation"]["actor"]["weapon_cooldown"] = 5
        self.assertFalse(votes())

    def test_preference_requires_better_trade_and_net_per_shooter(self):
        from target_feedback import supported_switches

        def drill(origin, actor, trade, net):
            return {
                "origin": origin,
                "replays": [origin + "-left", origin + "-right"],
                "votes": [{"context": ["PvT", 0, "main", actor, 48, 48, 51]}],
                "line_rewards": [
                    {"main": {"trade": 0, "score": 0}},
                    {"main": {"trade": trade, "score": net}},
                ],
            }

        yes = drill("a", 74, 50, 70)
        both = [yes, yes, drill("b", 74, -80, -80), drill("c", 83, 20, 10)]
        stalker, immortal = supported_switches(both)
        self.assertEqual(stalker["origins"], 2)
        self.assertEqual(stalker["trade"], -15)
        self.assertFalse(stalker["supported"])
        self.assertTrue(immortal["supported"])
        for x, y in ((0, 5), (10, -5)):
            self.assertFalse(supported_switches([drill("d", 74, x, y)])[0]["supported"])

    def test_credit_first_discharge_only_if_not_replaced(self):
        waiting = Mock(weapon_cooldown=0, engaged_target_tag=2)
        fired = Mock(weapon_cooldown=22, engaged_target_tag=2)
        replace = {"units": [1], "target": 3, "ability": 23, "result": 1}
        shot = (8, {1: fired}, [replace])
        self.assertEqual(
            first_shot([(4, {1: waiting}, [replace]), shot], 1, 2), ("replaced", 4)
        )
        self.assertEqual(first_shot([shot], 1, 2), ("fired", 8))
        self.assertEqual(first_shot([shot], 1, 3), ("unconfirmed_target", 8))
        self.assertEqual(
            first_shot([(4, {1: waiting}, [replace | {"queued": True}]), shot], 1, 2),
            ("fired", 8),
        )
        self.assertEqual(first_shot([], 1, 2), ("no_discharge", None))

    def test_ambiguous_switch_is_excluded(self):
        req = target(2)
        req["action"]["actions"].extend(target(3)["action"]["actions"])
        self.assertEqual(shots(req), {})


@unittest.skipUnless(find_spec("scipy"), "training requires SciPy")
class TargetRank(unittest.TestCase):
    def test_no_reserved_examples_and_one_vote_per_practice_origin(self):
        from target_rank import fit, score, train

        row = extract(game())[0]
        reverse = [*row[:6], 0, row[-1]]
        pro = fit([row, reverse], 1.0)
        lesson = fit([row, reverse], 1.0, practice=[row])
        repeated = fit([row, reverse], 1.0, practice=[row] * 4)

        def delta(model):
            a, b = row[-1]
            return score(model, "T", b) - score(model, "T", a)

        self.assertGreater(delta(lesson), delta(pro))
        self.assertAlmostEqual(delta(lesson), delta(repeated))
        reserved = [row[0], "test", *row[2:]]
        with self.assertRaises(ValueError):
            fit([row], 1.0, practice=[reserved])
        with self.assertRaises(ValueError):
            train([row, reserved])
        with self.assertRaisesRegex(ValueError, "partitions"):
            train([reserved], practice=[row])

    def test_ties_have_fractional_credit_for_every_method(self):
        from target_rank import fit, predictions

        row = extract(game())[0]
        row[-1][0] = row[-1][1]
        pred = next(predictions(fit([row], 1.0), [row]))
        for method in ("support", "repeat", "nearest", "learned"):
            self.assertEqual(pred[method], 0.5)
