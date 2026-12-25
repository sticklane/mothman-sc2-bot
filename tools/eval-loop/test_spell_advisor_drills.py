import unittest

from spell_advisor import QUIET, WINDOW, fit
from spell_advisor_drills import decisions, roster, score, summary


def duel(length):
    return {
        "start_loop": 100,
        "end_loop": 100 + length,
        "race": "Zerg",
        "enemy_race": "Protoss",
        "p1_start_types": {"viper": 2},
        "p2_start_types": {"immortal": 3, "colossus": 2},
    }


def cast(tick):
    return [tick, "Abduct", "Viper", "unit", "Immortal", "enemy"]


class DrillTests(unittest.TestCase):
    def test_short_fight_cannot_establish_quiet_or_full_interval(self):
        self.assertEqual(list(decisions(duel(WINDOW - 1), [])), [])
        rows = list(decisions(duel(24), [cast(99), cast(101), cast(102), cast(126)]))
        self.assertEqual([r["task"] for r in rows], ["active", "target"])
        self.assertEqual(rows[-1]["before"], ["Colossus", "Immortal"])
        self.assertEqual(rows[-1]["tick"], 101)

    def test_excludes_setup_wrong_caster_and_endpoint(self):
        events = [
            cast(99),
            cast(100 + WINDOW),
            [120, "Feedback", "HighTemplar", "unit", "Viper", "enemy"],
        ]
        rows = list(decisions(duel(WINDOW), events))
        self.assertEqual([r["label"] for r in rows], [QUIET])

    def test_unit_targets_require_relation_and_type(self):
        events = [[121, "Abduct", "Viper", "unit", "Viper", "ally"]]
        self.assertEqual([r["task"] for r in decisions(duel(121), events)], ["active"])
        self.assertEqual(
            roster({"high-templar": 1, "ghost": 0, "siege-tank-sieged": 2}),
            {"HighTemplar", "SiegeTank"},
        )

    def test_unsupported_matchups_and_frozen_reference(self):
        row = next(
            r for r in decisions(duel(WINDOW), [cast(111)]) if r["task"] == "target"
        )
        self.assertIn("skip", score({}, row))
        model = fit([row, dict(row, label="Carrier"), dict(row, label="Carrier")])
        pred = score(model, row)
        self.assertEqual(pred["baseline"], "Carrier")
        self.assertEqual(pred["advisor"], "Immortal")
        self.assertEqual(pred["roster"], "Immortal")
        self.assertEqual(
            pred["advisor"], score(model, dict(row, label="Oracle"))["advisor"]
        )

    def test_equal_scenario_weight(self):
        row = {
            "task": "choice",
            "scenario": "a",
            "label": "Feedback",
            "advisor": "Feedback",
            "baseline": "Feedback",
            "advisor_brier": 0,
            "baseline_brier": 0,
        }
        scores = summary(
            [row, row, dict(row, scenario="b", advisor=QUIET, advisor_brier=2)]
        )["choice"]
        self.assertEqual(scores["advisor_accuracy"], 0.5)
        self.assertEqual(scores["advisor_brier"], 1)
