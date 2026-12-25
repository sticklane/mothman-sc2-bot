import unittest

from tactical_advisor import (
    concurrent_examples,
    contacts,
    evaluate,
    fit,
    predict,
    samples,
)


def contact(actions, events=(), end=1000, offset=3):
    units = {}
    positions = []
    for k, x in enumerate((0, 1, 2, 6, 9), 1):
        us = k < 4
        units[str(k)] = [
            1 if us else 2,
            0,
            "Marine" if us else "Zealot",
            x,
            0,
            None,
            [],
        ]
        positions.append([240, k, x, 0])
        if us:
            positions.append([480, k, x + offset, 0])
    data = {"units": units, "positions": positions, "events": events}
    return list(samples(data, actions, {1: {"replay": "a", "split": "train"}}, end))


class Tactics(unittest.TestCase):
    def test_only_future_orders_and_sampled_tags_label_the_contact(self):
        commands = [
            [240, 1, [1], "target", 4, None],
            [241, 1, [100], "target", 4, None],
            [242, 1, [2], "move", None, (-3, 0)],
            [243, 1, [1], "target", 5, None],
            [244, 1, [1], "target", 4, None],
        ]
        (row,) = contact(commands, [[330, "kill", 2, 4, 1]])
        self.assertEqual(row["target"]["loop"], 243)
        self.assertEqual(
            row["y"],
            {
                "target_order": False,
                "nearest": False,
                "move_away": True,
                "advance": True,
                "loss": True,
            },
        )
        (other,) = contact(
            [[331, 1, [1], "target", 4, None]], [[331, "kill", 2, 4, 1]], offset=-3
        )
        self.assertEqual(other["x"], row["x"])
        self.assertEqual(other["y"], {"loss": False, "advance": False})

    def test_missing_follow_up_and_bot_order_coverage(self):
        self.assertEqual(contact([], end=329), [])
        (row,) = contact(None, [[255, "target", 1, 2, 4]], end=340)
        self.assertEqual(row["y"], {"nearest": True, "loss": False})
        (row,) = contact(None, end=340)
        self.assertEqual(row["y"], {"loss": False})

    def test_parallel_fights_do_not_share_commands_or_outcomes(self):
        units = {}
        points = []
        for offset in (0, 40):
            for k, x in enumerate((0, 2, 5), 1):
                who = 1 if k == 1 else 2
                units[str(k + offset)] = [
                    who,
                    0,
                    "Marine" if who == 1 else "Zealot",
                    x + offset,
                    0,
                    None,
                    [],
                ]
                points.append([240, k + offset, x + offset, 0])
        data = {
            "units": units,
            "positions": points,
            "events": [[260, "kill", 2, 42, 41]],
        }
        actions = [
            [241, 1, [1, 41], "move", None, (50, 0)],
            [242, 1, [1], "target", 42, None],
            [243, 1, [41], "target", 43, None],
            [244, 1, [1], "target", 2, None],
        ]
        a, b = samples(data, actions, {1: {}}, 400)
        self.assertEqual((a["site"], b["site"], a["sites"]), (0, 1, 2))
        self.assertEqual(a["y"], {"loss": False, "nearest": True, "target_order": True})
        self.assertEqual(b["y"], {"loss": True, "nearest": False, "target_order": True})
        self.assertEqual((a["target"]["loop"], b["target"]["loop"]), (244, 243))
        heldout = [dict(r, replay="game", split="validation") for r in (a, b)]
        self.assertEqual(concurrent_examples([heldout[0]] * 2, fit([])), [])
        (example,) = concurrent_examples(heldout, fit([]))
        self.assertEqual({r["site"] for r in example}, {0, 1})

    def test_boundary_tag_only_belongs_to_one_site(self):
        frame = {
            1: (1, "marine", 0, 0),
            2: (2, "zealot", 0, 0),
            3: (1, "marine", 24, 0),
            4: (2, "zealot", 24, 0),
            5: (1, "marine", 12, 0),
        }
        left, right = contacts(frame)
        self.assertEqual(set(left[0]), {1, 5})
        self.assertEqual(set(right[0]), {3})
        self.assertEqual(list(contacts(dict(reversed(frame.items())))), [left, right])

    def test_replay_split_and_support(self):
        (train,) = contact([])
        test = dict(train, split="validation")
        with self.assertRaises(ValueError):
            evaluate([train, test])
        with self.assertRaises(ValueError):
            fit([test])
        weights = fit([train] * 5)
        self.assertEqual(predict(weights, train["x"], "advance")[2], 1)
        model, _, advice = evaluate(
            [train, dict(test, replay="b"), dict(test, replay="c", split="bot")]
        )
        self.assertEqual(model, fit([train]))
        self.assertFalse(advice)
