import json
import unittest

from spell_advisor import (
    FOLLOW,
    QUIET,
    WINDOW,
    cohorts,
    evaluate,
    fit,
    predict,
    samples,
)


def game(events=()):
    return {
        "key": "a",
        "side": 1,
        "matchup": "PvZ",
        "year": 2024,
        "end": 100 + 2 * WINDOW,
        "seen": {"Viper": [99], "Queen": [100], "Infestor": [400]},
        "spells": {"commands": True, "events": events},
    }


def feedback(tick, target="Viper"):
    return [tick, "Feedback", "HighTemplar", "unit", target, "enemy", 1, 3, "attempt"]


OWN = {"seen": {"HighTemplar": [100]}}


class SpellAdvisorTests(unittest.TestCase):
    def test_no_incomplete_or_missing_stream_negatives(self):
        self.assertFalse(list(samples(dict(game(), spells={"commands": False}), OWN)))
        self.assertFalse(list(samples(dict(game(), end=99 + WINDOW), OWN)))
        self.assertFalse(list(samples(game(), {"seen": {}})))
        self.assertEqual([x["label"] for x in samples(game(), OWN)], [QUIET, QUIET])

    def test_prior_history_only_and_target_repeated_clicks(self):
        g = game([feedback(100), feedback(101), feedback(100 + WINDOW, "Infestor")])
        rows = list(samples(g, OWN))
        a, b = [r for r in rows if r["task"] == "target"]
        self.assertEqual(a["before"], ["Viper"])
        self.assertEqual(a["context"], "none")
        self.assertEqual(b["context"], "Viper")
        self.assertEqual(b["label"], "Infestor")
        self.assertEqual(b["before"], ["Infestor", "Queen", "Viper"])
        self.assertEqual(
            [x["label"] for x in rows if x["task"] == "choice"],
            ["Feedback", "Feedback"],
        )

    def test_followup_after_only_and_censored_tail(self):
        end = game()["end"]
        g = game([feedback(110), feedback(end - 1)])
        own = dict(
            OWN,
            events={
                "HighTemplar": [
                    [110, 0, 0, 7],
                    [110 + FOLLOW, 0, 0, 2],
                    [111 + FOLLOW, 0, 0, 5],
                ]
            },
        )
        self.assertEqual(
            [x["kills"] for x in samples(g, own) if x["task"] == "followup"], [2, None]
        )

    def test_point_orders_do_not_invent_unit_targets(self):
        g = game(
            [
                [
                    101,
                    "Psionic Storm",
                    "HighTemplar",
                    "point",
                    None,
                    None,
                    4,
                    3,
                    "attempt",
                ]
            ]
        )
        rows = list(samples(g, OWN))
        self.assertEqual(rows[0]["label"], "Psionic Storm")
        self.assertFalse(any(r["task"] == "target" for r in rows))

    def test_duplicate_and_reversed_sides_grouped_in_later_year(self):
        a = game()
        b = dict(a, side=2, seen=OWN["seen"])
        later = [
            dict(a, key="b", year=2025, side=2),
            dict(b, key="b", year=2025, side=1),
        ]
        index = {"pro": {"games": [a, b, *later]}, "games": []}
        self.assertEqual(
            [(k, g["key"]) for k, g, _ in cohorts(index)],
            [("recent", "b"), ("recent", "b")],
        )

    def test_unknown_class_is_scored_and_prediction_survives_reload(self):
        train = list(samples(game([feedback(100)]), OWN))
        model = fit(train)
        reloaded = json.loads(json.dumps(model, sort_keys=True))
        row = next(r for r in train if r["task"] == "target")
        other = dict(row, label="UnknownType")
        self.assertEqual(predict(model, row), predict(reloaded, other))
        result, _ = evaluate(model, [other])
        self.assertEqual(result["target"]["unseen"], 1)
        self.assertEqual(result["target"]["brier"], 2.0)
