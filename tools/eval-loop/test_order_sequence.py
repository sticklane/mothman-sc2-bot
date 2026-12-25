import unittest
from importlib.util import find_spec

from duel_advisor import classified
from order_sequence import LENGTH, decisions, sequence
from sequence_advisor import (
    coverage,
    examples,
    features,
    fit,
    partitions,
    predict,
    review,
    scores,
)


def command(tick, group=(1, 2), kind="target", target=3, side=1):
    return tick, side, group, kind, target, None


class Sequences(unittest.TestCase):
    def setUp(self):
        self.units = {
            str(i): [1 if i <= 2 else 2, 0, name, 0, 0, None, []]
            for i, name in enumerate(("Marine", "Marine", "Zergling", "Roach"), 1)
        }

    def study(self, *orders, end=30):
        return decisions({"units": self.units}, [command(10), *orders], 1, "TvZ", end)

    def test_selection_is_one_example_with_a_shared_recipient(self):
        game = self.study(
            command(11, (4,), side=2),
            command(12, (5,), "other"),
            command(26, (2,), target=4),
        )
        self.assertEqual(
            game["rows"],
            [
                [
                    10,
                    "marine",
                    "zergling",
                    [[1, 0, 0, 0, 0, 1, 1.0, 1.0, 0.125, 0.0]],
                    "switch",
                ]
            ],
        )
        self.assertEqual(game["counts"]["truncated"], 1)

    def test_censor_missing_and_ambiguous_evidence(self):
        for order, reason in [
            (command(10), "same_tick"),
            (command(11, ()), "unknown_selection"),
            (command(11, kind="other"), "other_order"),
            (command(11, target=9), "unknown_target"),
        ]:
            self.assertEqual(self.study(order, end=18)["counts"][reason], 1)
        self.assertEqual(self.study(end=25)["counts"]["truncated"], 1)
        self.units["3"][5] = 20
        self.assertEqual(self.study()["counts"]["target_gone"], 1)
        self.assertEqual(self.study(command(19))["rows"][0][-1], "repeat")

    def test_unknown_order_is_a_boundary_only_when_requested(self):
        log = [(12, 987, 1, [1], None), (16, 16, 2, [1], [2, 3])]
        self.assertEqual(list(classified(log, lambda _: set())), [])
        self.assertEqual(
            list(classified(log, lambda _: set(), include_other=True)),
            [(12, 1, [1], "other", None, None)],
        )

    def test_dead_or_incompatible_recipients(self):
        self.units["1"][5] = 14
        self.units["2"][5] = 14
        self.assertEqual(self.study()["counts"]["actor_gone"], 1)
        self.units["1"][2] = self.units["2"][2] = "Zergling"
        self.units["3"][2] = "Medivac"
        self.assertEqual(self.study()["counts"]["no_army"], 1)

    def test_later_commands_and_morphs_do_not_change_current_features(self):
        self.units["1"][6] = [(11, "Ghost")]
        quiet = self.study(command(27))["rows"][0]
        move = self.study(command(11, kind="move", target=None))["rows"][0]
        self.assertEqual(quiet[:-1], move[:-1])
        self.assertEqual((quiet[-1], move[-1]), ("quiet", "move"))

    def test_history_clears_and_control_cannot_read_earlier_orders(self):
        recent = [command(7), command(8, ()), command(9, (1,)), command(10)]
        steps = sequence(recent, 10, {1, 2}, 3)
        self.assertEqual(len(steps), 2)
        self.assertEqual(steps[0][6], 0.5)
        self.assertEqual(features((), steps, {}, 1), features((), steps[-1:], {}, 1))
        self.assertNotEqual(
            features((), steps, {}, LENGTH, True),
            features((), steps[-1:], {}, LENGTH, True),
        )

    def test_replay_and_map_split(self):
        a = {"digest": "a", "split": "train"}
        b = {"digest": "b", "split": "validation"}
        self.assertEqual(
            partitions([a, b], {"a": "[ESL] Oceanborn", "b": "Oceanborn LE"}), ([], [b])
        )
        with self.assertRaises(ValueError):
            partitions([a, dict(a, split="validation")])
        with self.assertRaises(ValueError):
            partitions([dict(b, split="drill")])

    def test_silence_and_repeat_have_distinct_labels(self):
        game = dict(self.study(command(11)), digest="test")
        rows = list(examples([game]))
        report = scores(rows, [[0, 1, 0, 0, 0, 0, 0], [1, 0, 0, 0, 0, 0, 0]])
        self.assertEqual(report["correct"], 2)
        self.assertEqual(report["quiet"]["positive"], 1)
        self.assertEqual(report["changed"]["positive"], 0)
        self.assertEqual(coverage(rows, [game])[0]["training_games"], 1)
        self.assertEqual(coverage([], [game])[0]["training_games"], 0)

    @unittest.skipUnless(find_spec("torch"), "needs torch")
    def test_exported_network_round_trip(self):
        import json

        import torch

        rows = list(examples([dict(self.study(command(11)), digest="test")]))
        model = fit(rows, LENGTH, 42, True)
        actual = predict(json.loads(json.dumps(model)), rows)
        self.assertTrue(torch.equal(actual, predict(model, rows)))
        self.assertTrue(torch.allclose(actual.sum(1), torch.ones(len(rows))))

    @unittest.skipUnless(find_spec("torch"), "needs torch")
    def test_review_excludes_unseen_groups_and_matches(self):
        from unittest.mock import patch

        import torch

        game = dict(self.study(command(11)), digest="test", path="p")
        rows = list(examples([game]))
        p = torch.tensor([[1.0, 0, 0, 0, 0, 0, 0], [1.0, 0, 0, 0, 0, 0, 0]])
        with patch("sequence_advisor.predict", return_value=p):
            self.assertEqual(review([{}], [game], coverage([], [game])), [])
            (case,) = review([{}], [game], coverage(rows, [game]))
        self.assertEqual(
            (case["tick"], case["forecast"], case["observed"]), (10, "quiet", "repeat")
        )

    def test_mixed_group_is_not_assigned_to_a_single_unit_type(self):
        self.units["2"][2] = "Marauder"
        for recipient in (1, 2):
            result = self.study(command(15, (recipient,)), end=27)
            self.assertEqual(result["rows"][0][1], "mixed")
            self.assertEqual(result["rows"][0][-1], "repeat")

    def test_repeats_distinguish_new_recipients_without_leaking_future_selection(self):
        inputs = []
        for tags, expected in [((2, 1), "same"), ((1,), "subset"), ((2, 5), "added")]:
            game = self.study(command(12, tags))
            self.assertEqual(game["repeats"], [[10, "marine", "zergling", expected]])
            inputs.append(game["rows"][0])
        self.assertEqual(inputs[1:], inputs[:1] * 2)
