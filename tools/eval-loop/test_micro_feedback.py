"""Exercise split boundaries and preference direction on tiny synthetic drills."""

import copy
import unittest
from importlib.util import find_spec

from micro_imitation import ACTIONS, PREVIOUS
from micro_sparring import fixtures, repeats_contact


class FeedbackTests(unittest.TestCase):
    def setUp(self):
        self.a = {
            "id": "example",
            "origin_match_id": "train-game",
            "race": "Zerg",
            "enemy_race": "Terran",
            "start_loop": 380,
            "end_loop": 1340,
            "end_reason": "mineral_defense_complete",
            "opponent_mode": "self",
            "duel_seed": 9,
            "p2_bot": "teacher",
            "p1_start_xy": [10, 20],
            "p1_start_types": {"roach": 3},
            "p2_start_types": {"marine": 6},
            "applied_p1_upgrade_ids": [],
            "applied_p2_upgrade_ids": [],
            "rival_sha256": "same",
            "rival_accepted": 3,
            "two_base_valid": True,
        }
        self.splits = {"train-game": "train"}

    @unittest.skipUnless(find_spec("torch"), "training requires PyTorch")
    def test_reject_holdout_unknown_and_reserved_practice(self):
        from micro_feedback import check_pair

        self.assertIsNone(check_pair(self.a, self.a, self.splits, set()))
        for fold in ("test", "validation", "ladder", None):
            self.assertEqual(
                check_pair(self.a, self.a, {"train-game": fold}, set()),
                "reserved_origin",
            )
        self.assertEqual(
            check_pair(self.a, self.a, self.splits, {"train-game"}), "reserved_origin"
        )

    @unittest.skipUnless(find_spec("torch"), "training requires PyTorch")
    def test_different_seed_roster_opponent_and_failed_runs_do_not_vote(self):
        from micro_feedback import check_pair

        for change in (
            {"duel_seed": 3},
            {"end_loop": 900},
            {"rival_sha256": "changed"},
            {"p2_start_types": {"marine": 5}},
            {"rival_accepted": 0},
            {"two_base_valid": False},
            {"p1_start_xy": [20, 10]},
        ):
            self.assertIsNotNone(
                check_pair(self.a, self.a | change, self.splits, set())
            )

    def test_demonstrations_do_not_cross_folds_or_reuse_old_exam_origins(self):
        def battle(tick, x):
            return [
                tick,
                "Home expansion",
                0,
                0,
                0,
                50,
                ["Roach"],
                ["Marine"],
                0,
                0,
                True,
                x,
                50,
            ]

        player = {
            "cohort": "pro",
            "match": "ZvT",
            "map": "x",
            "patch": "x",
            "side": 1,
            "rows": [battle(20, 0), battle(40, 35)],
        }
        cases = [player | {"sha": sha} for sha in ("train-game", "test-game", "unused")]
        splits = self.splits | {"test-game": "test"}
        for fold in ("train", "test"):
            (case,) = list(fixtures(cases, splits, 1, fold=fold))
            self.assertEqual(case["origin_match_id"], fold + "-game")
            self.assertEqual(case["p1_units"][0][:2], ["drone", 14])
            self.assertTrue(case["p2_natural_units"])
        self.assertFalse(
            list(
                fixtures(
                    [
                        player
                        | {"sha": "train-game", "rows": [battle(1, 1), battle(40, 5)]}
                    ],
                    splits,
                )
            )
        )

    def test_contact_requires_the_same_sides_at_the_same_base(self):
        forces = [[["marine"]], [["roach"]], [["marauder"]], [["zergling"]]]
        self.assertTrue(repeats_contact(forces, "main", {(48, 110)}))
        self.assertFalse(repeats_contact(forces, "main", {(110, 48)}))
        self.assertFalse(repeats_contact(forces, "main", {(48, 105)}))
        self.assertFalse(repeats_contact(forces, "natural", {(48, 110)}))

    def test_curriculum_selects_new_contacts_matching_training_shortfalls(self):
        def player(sha, unit):
            return {
                "cohort": "pro",
                "sha": sha,
                "match": "ZvT",
                "map": "x",
                "patch": "x",
                "side": 1,
                "rows": [
                    [
                        tick,
                        "Home expansion",
                        0,
                        0,
                        0,
                        50,
                        [unit],
                        ["Marine"],
                        0,
                        0,
                        True,
                        x,
                        50,
                    ]
                    for tick, x in ((20, 0), (40, 35))
                ],
            }

        players = [player("prior", "Roach"), player("a", "Queen"), player("b", "Roach")]
        splits = {r["sha"]: "train" for r in players}
        (old,) = fixtures(players[:1], splits, 1)
        score = {"case": old["id"], "origin": "prior", "scores": [300, 150]}
        history = [
            (
                {"scenarios": [old]},
                {
                    "pairs": [
                        score,
                        score | {"skip": "invalid_pressure", "scores": [0, 900]},
                    ]
                },
            )
        ]
        (case,) = fixtures(players, splits, 1, rounds=history)
        self.assertEqual(case["origin_match_id"], "b")
        self.assertEqual(case["evidence"]["practice_gap"], 150)
        self.assertEqual(case["evidence"]["roster_overlap"], 1)
        with self.assertRaises(ValueError):
            list(fixtures(players, splits, 1, fold="test", rounds=history))
        with self.assertRaises(ValueError):
            list(fixtures(players, splits | {"prior": "test"}, 1, rounds=history))

        # A large historical whole-game loss should not displace a verified
        # local preference. Prefer the switched actor even when a different
        # roster has more of the original army.
        old["p1_units"].append(["queen", 1])
        old["p1_units"].append(["zergling", 1])
        players[2]["rows"][0][6] = ["Roach", "Zergling"]
        history[0][1]["pairs"].append(
            score
            | {
                "credited_fronts": ["main"],
                "line_rewards": [{"main": {"score": 25}}, {"main": {"score": 5}}],
                "switches": [{"actor": 126, "nearest": 48, "front": "main"}],
            }
        )
        (case,) = fixtures(players, splits, 1, rounds=history, local_only=True)
        self.assertEqual(case["origin_match_id"], "a")
        self.assertEqual(case["evidence"]["practice_gap"], 20)
        self.assertTrue(case["evidence"]["repeated_contact_types"])

    @unittest.skipUnless(find_spec("torch"), "training requires PyTorch")
    def test_update_favors_winning_actions_without_learning_from_test(self):
        import torch
        from micro_feedback import adapt

        torch.set_num_threads(1)
        width = 4 + len(PREVIOUS) + 10
        model = {
            "encoder": {"w": [[0.0] * width], "b": [1.0]},
            "kinds": [48, 110],
            "heads": [{"w": [[0.0] for _ in ACTIONS], "b": [0.0] * len(ACTIONS)}],
        }

        def row(fold, label, weight=1.0):
            return [None, fold, "TvZ", 0, 1, 0, 48, 110, 0, [0.0] * 10, label, weight]

        x = [row("drill", 0)]
        y = [row("drill", 1, 0.5)] * 2
        pro = [
            row(fold, label)
            for label in range(len(ACTIONS))
            for fold in ("train", "validation")
        ]
        original = copy.deepcopy(model)
        change, record = adapt(model, "T", [("T", x, y, 100)], pro + [row("test", 0)])
        self.assertGreater(change["b"][1], change["b"][0])
        self.assertEqual(record["practice_scores"]["preferred_top1_before"], 0)
        self.assertEqual(record["practice_scores"]["preferred_top1_after"], 1)
        self.assertLessEqual(record["kl"], 0.005)
        self.assertEqual(model, original)
        self.assertEqual(
            change, adapt(model, "T", [("T", y, x, -100)], pro + [row("test", 3)])[0]
        )
        self.assertRaises(ValueError, adapt, model, "T", [], pro)
