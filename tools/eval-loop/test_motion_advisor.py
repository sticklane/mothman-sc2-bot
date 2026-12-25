import json
import unittest
from importlib.util import find_spec

from compare_motion import compare, evaluate
from duel_advisor import command_pair, displacement, freeze, spatial, spatial_scores
from map_orders import contact, motion, records
from motion_advisor import (
    attack_counts,
    binary_scores,
    contact_matches,
    crossing_routes,
    decisions,
    drill_rows,
    fit,
    infer,
    metrics,
    predict,
    split_pro,
    travel_label,
)


class MotionTest(unittest.TestCase):
    def test_paired_results_count_games_and_observed_labels_separately(self):
        r = ("drill", "same", ("ZvZ", "roach", "far left"), [], None, "enemy base 1")
        q = ("drill", "other", ("PvZ", "middle center"), [], "move", None)
        a = ("move", "far left")
        b = ("attack", "enemy base 1")
        training = [
            ("train", "pro", ("ZvZ", unit, "far left"), [], None, "enemy base 1")
            for unit in ("roach", "roach", "mutalisk")
        ]
        paired = compare([r, r, q], [a, a, a], [b, b, b], training)
        self.assertEqual(paired["crossings"][0]["training_games"], 1)
        self.assertEqual(paired["crossings"][0]["training_samples"], 2)
        self.assertEqual(
            paired["games"], {"arrival": {"better": 1}, "order": {"worse": 1}}
        )
        self.assertEqual(paired["crossings"][0]["after"], 2)
        self.assertEqual(paired["crossings"][0]["before"], 0)
        self.assertEqual(paired["change_in_correct_by_replay"]["same"], {"arrival": 2})

    def test_compare_rejects_training_mismatch_and_overlap(self):
        from unittest.mock import Mock

        model = {"train_games": ["pro"]}
        with self.assertRaisesRegex(ValueError, "matching pro"):
            evaluate((model, {"train_games": []}), None, [])
        batch = Mock()
        batch.read_bytes.return_value = b'{"duels":[{"replay":"pro","samples":[]}]}'
        with self.assertRaisesRegex(ValueError, "multiple sets"):
            evaluate((model, model), None, [batch])

    def test_crossings_separate_shared_commands_and_missing_arrivals(self):
        r = {
            "matchup": "TvZ",
            "replay": "a",
            "tick": 4,
            "tag": 1,
            "zone": "middle center",
            "actual_arrival": "far left",
            "predicted_arrival": "middle center",
        }
        first, second = crossing_routes(
            [
                r,
                dict(r, tag=2, predicted_arrival="far left"),
                dict(r, replay="b", predicted_arrival="far center"),
                dict(r, matchup="PvZ", replay="c", predicted_arrival="far left"),
                dict(r, actual_arrival=None),
                dict(r, actual_arrival="middle center"),
            ]
        )
        self.assertEqual(
            [
                first[k]
                for k in ("games", "windows", "samples", "correct", "predicted_stay")
            ],
            [2, 2, 3, 1, 1],
        )
        self.assertEqual(first["example_miss"], r)
        self.assertIsNone(second["example_miss"])

    def test_rotate_and_translate(self):
        sites = {1: [(0, (0, 0))], 2: [(0, (100, 0))]}
        a = motion((20, 15), (15, 10), (70, 30), 1, sites)
        self.assertEqual(a, motion((80, -15), (85, -10), (30, -30), 2, sites))
        rotated = {1: [(0, (5, 10))], 2: [(0, (5, 110))]}
        self.assertEqual(a, motion((-10, 30), (-5, 25), (-25, 80), 1, rotated))
        self.assertEqual(
            motion((0, 0), None, None, 1, sites)[2:8], (False, 0, 0, False, 0, 0)
        )

    def test_spawn_frame_relabels_context_order_and_arrival_together(self):
        data = {
            "units": {
                1: [1, 0, "Nexus", 0, 0, None, []],
                2: [2, 0, "Hatchery", 100, 0, None, []],
                3: [1, 0, "Stalker", 10, 10, None, []],
                4: [1, 100, "Nexus", 50, 0, None, []],
            },
            "positions": [(240, 3, 46, 1), (480, 3, 54, 1)],
        }
        orders = [
            (200, 1, [3], "move", None, (50, 1)),
            (260, 1, [3], "attack", None, (52, 1)),
        ]

        def sample(lanes):
            return next(
                records(data, orders, 1, 540, "PvZ", with_motion=True, spawn_only=lanes)
            )

        (standard, x), (lane, y) = sample(False), sample(True)
        self.assertEqual(x, y)
        for key in ("arrival", "location", "destination"):
            self.assertEqual(standard[-1][key], "own base 2")
            self.assertEqual(lane[-1][key], "middle center")
        self.assertEqual((standard[8], lane[8]), ("own base 2", "middle center"))
        self.assertEqual(travel_label(y, lane[-1]["travel"]), (1, 0))
        self.assertIsNone(travel_label(y, None))
        self.assertEqual(travel_label(y, (-1, 1)), (-6, 6))

    @unittest.skipUnless(find_spec("torch"), "optional training dependency")
    def test_travel_supervision_is_removed_from_frozen_policy(self):
        row = ("train", "x", ("marine", "middle center"), [0.0] * 9)
        rows = [
            (*row, "move", "home center", (-1, 0)),
            (*row, "attack", "far center", (2, 1)),
            (*row, "hold", None, None),
        ]
        model = json.loads(json.dumps(fit(rows)))
        self.assertEqual(len(model["labels"]), 2)
        self.assertEqual(len(model["weights"]["2.bias"]), 5)
        self.assertEqual(predict(model, rows), predict(model, [r[:6] for r in rows]))

    def test_future_orders_and_positions_are_labels_only(self):
        units = {
            1: [1, 0, "Nexus", 0, 0, None, []],
            2: [2, 0, "Hatchery", 100, 0, None, []],
            3: [1, 0, "Zealot", 10, 10, None, []],
        }

        def row(end):
            data = {
                "units": units,
                "positions": [(0, 3, 20, 1), (240, 3, 30, 1), (480, 3, end, 1)],
            }
            orders = [
                (200, 1, [3], "move", None, (40, 1)),
                (270, 1, [3], "attack", None, (end, 1)),
            ]
            return next(
                r
                for r in records(data, orders, 1, 500, "PvZ", with_motion=True)
                if r[0][3] == 240
            )

        (a, x), (b, y) = row(90), row(30)
        self.assertNotEqual(a[-1]["arrival"], b[-1]["arrival"])
        self.assertEqual(x, y)
        self.assertEqual((x[3], x[6]), (0.1, 0.1))
        self.assertEqual(
            command_pair([(9, "move", [1, 2]), (10, "attack", [4, 5])], 10)[0][2],
            [1, 2],
        )
        self.assertEqual(displacement((0, 0), (1, 0), "a", "a"), "stationary sample")
        self.assertEqual(displacement((0, 0), (1, 0), "a", "b"), "cross")

    def test_local_contact_excludes_actor_and_distant_enemies(self):
        allies = [(1, (0, 0)), (2, (1, 1)), (3, (12, 0))]
        enemies = [("marine", (2, 0)), ("reaper", (13, 0))]
        self.assertEqual(contact((0, 0), 1, allies, enemies), ("marine", 0, 2, 1))
        self.assertEqual(contact((0, 0), 1, allies, []), (None, 6, 2, 0))
        self.assertEqual(
            contact((0, 0), 1, [], [("marine", (12, 0))]), ("marine", 5, 0, 1)
        )
        with self.assertRaisesRegex(ValueError, "contact"):
            list(drill_rows([{"replay": "a", "samples": [{}]}], contact=True))

    def test_contact_support_counts_games_and_excludes_unseen_opponents(self):
        def row(digest, label, nearest="zealot"):
            fields = ("TvP", "marine", "unknown", None, True, nearest, 3, 1, 2, "home")
            return "train", digest, fields, (), label, None

        drills = [row("d", "target"), row("d", "move"), row("d", "target", None)]
        train = [row(i, "attack") for i in range(4)] * 2
        self.assertFalse(contact_matches(drills, attack_counts(train).items()))
        train.append(row(4, "target"))
        ref = json.loads(json.dumps(list(attack_counts(train).items())))
        (match,) = contact_matches(drills, ref)
        self.assertEqual(match["distance_upper"], 8)
        self.assertEqual(match["pro"], {"games": 5, "attacks": 9, "direct": 1})
        self.assertEqual(match["drill"], {"games": 1, "attacks": 1, "direct": 1})

    def test_attack_decisions_keep_separate_denominators(self):
        rows = [
            (None, None, None, None, order)
            for order in ("move", None, "attack", "target")
        ]
        scores = decisions(rows, [(0.1, 0.9), (0.9, 1), (0.2, 0.5), (0.7, 0.5)])
        self.assertEqual(scores["attack"]["samples"], 3)
        self.assertEqual(scores["attack"]["true_positive"], 1)
        self.assertEqual(scores["attack"]["average_precision"], 1.0)
        direct = scores["direct_given_attack"]
        self.assertEqual(direct["samples"], 2)
        self.assertEqual(direct["positive"], 1)
        self.assertEqual(direct["average_precision"], 0.5)
        self.assertEqual(direct["brier"], 0.25)
        self.assertIsNone(binary_scores([])["brier"])
        self.assertIsNone(binary_scores([(0.5, False)])["average_precision"])

    @unittest.skipUnless(find_spec("torch"), "optional training dependency")
    def test_attack_probabilities_condition_on_attack_logits_only(self):
        model = {
            "labels": [["target", "move", "attack"], ["home"]],
            "vocabulary": [],
            "weights": {
                "0.weight": [[0.0] * 9],
                "0.bias": [0.0],
                "2.weight": [[0.0]] * 4,
                "2.bias": [0.0, 0.0, 0.0, 0.0],
            },
        }
        rows = [("drill", "x", (), [0.0] * 9, x, None) for x in ("attack", "move")]
        _, probs = infer(model, rows)
        self.assertEqual(probs[0], probs[1])
        self.assertAlmostEqual(probs[0][0], 2 / 3)
        self.assertAlmostEqual(probs[0][1], 0.5)

    def test_point_order_conditions_destination_only(self):
        model = freeze(
            [
                ["order", ["TvZ", 0], {"move": 2}, 2],
                [
                    "order",
                    ["TvZ", "marine", "middle", "unknown", False],
                    {"move": 6},
                    6,
                ],
                ["destination", ["TvZ", 1, "move"], {"A": 1}, 1],
                ["destination", ["TvZ", 2, "attack"], {"B": 99}, 9],
                [
                    "destination",
                    ["TvZ", "marine", "middle center", "unknown", None, "move"],
                    {"A": 9},
                    5,
                ],
                ["arrival", ["TvZ", 1], {"B": 9}, 9],
                [
                    "arrival",
                    ["TvZ", "marine", "middle center", "unknown", None],
                    {"A": 99},
                    4,
                ],
            ]
        )
        context = ("TvZ", "marine", "middle center", "unknown", False)
        row = spatial(model, context, None, "move", "A", ("B", "cross"))
        self.assertIsNone(row["arrival"]["forecast"])
        self.assertEqual(row["destination"]["forecast"]["baseline"], "A")
        stats = spatial_scores([{"zone": "B", "spatial": row}])
        self.assertEqual(stats["destination"]["crossed_correct"], 1)
        self.assertEqual(stats["arrival"]["scored"], 0)
        self.assertEqual(spatial(model, context, None, None, None, None), {})

    def test_splits_and_denominators(self):
        with self.assertRaises(ValueError):
            split_pro([("train", "x"), ("validation", "x")])
        with self.assertRaises(ValueError):
            split_pro([("drill", "y")])
        with self.assertRaises(ValueError):
            list(drill_rows([{"replay": "x", "samples": []}] * 2))
        rows = [
            ("drill", "x", ("a",), [], None, "b"),
            ("drill", "x", ("a",), [], "move", None),
        ]
        scores = metrics(rows, [("attack", "b"), ("move", "a")])
        self.assertEqual(scores["order"], {"samples": 1, "correct": 1})
        self.assertEqual(scores["arrival"]["crossed_correct"], 1)

    @unittest.skipUnless(find_spec("torch"), "optional training dependency")
    def test_frozen_predictions_ignore_labels(self):
        row = ("train", "x", ("marine", "home center"), [0.0] * 9)
        rows = [
            (*row, "move", None),
            (*row, None, "far center"),
            (*row, "attack", "home center"),
        ]
        model = json.loads(json.dumps(fit(rows)))
        guesses = predict(model, rows)
        self.assertEqual(len(set(guesses)), 1)
