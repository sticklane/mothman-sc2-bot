import unittest
from types import SimpleNamespace
from unittest.mock import patch

from first_attack import (
    HANDOFF,
    POINT,
    assignments,
    capture,
    decide,
    run,
    still_attacking,
    withdrawing,
)
from first_attack_results import summarize


def fighter(tag, kind, x, y):
    return SimpleNamespace(
        tag=tag,
        unit_type=kind,
        pos=SimpleNamespace(x=x, y=y),
        display_type=1,
        health=40,
        shield=20,
        weapon_cooldown=0,
        orders=[],
    )


def lines():
    return [
        [fighter(1, 48, 0, 0), fighter(2, 48, 0, 2)],
        [fighter(3, 105, 5, 1)],
        [fighter(4, 9, 7, 0), fighter(5, 9, 7, 2)],
    ]


class FirstAttackTest(unittest.TestCase):
    def test_model_selects_type_and_shooters_select_units(self):
        groups = lines()
        pred = {"target": {"baneling": 0.9, "zergling": 0.1}, "direct": 0.03}
        with patch("first_attack.predict", return_value=[pred]):
            row, choices = decide(
                "TvZ",
                groups,
                {48: "marine", 105: "zergling", 9: "baneling"},
                {"marine": (5, 5)},
                None,
            )
        self.assertEqual(row["previous"], "unknown")
        self.assertIsNone(row["choice"])
        self.assertEqual(choices, {"support": 3, "rank": 4, "point": POINT})
        self.assertEqual(
            assignments(groups, choices["rank"]), [([1], 23, 4), ([2], 23, 5)]
        )

    def test_withdrawal_uses_target_motion_and_preserves_reachable_shots(self):
        before = {1: [1, 0, 0, 0], 2: [1, 0, 7, 0]}
        after = {1: [1, 0, 1, 0], 2: [1, 0, 7.5, 0]}
        self.assertTrue(withdrawing(before, after, [1], 2, 6))
        self.assertFalse(withdrawing(before, after, [1], 2, 7))
        self.assertFalse(withdrawing(before, before, [1], 2, 6))
        self.assertFalse(withdrawing(before, {1: after[1]}, [1], 2, 6))

    def test_groups_release_independently(self):
        before = {1: [1, 0, 0, 0], 2: [1, 0, 7, 0], 3: [1, 0, 0, 1], 4: [1, 0, 7, 1]}
        after = {**before, 2: [1, 0, 8, 0], 4: [1, 0, 6, 1]}
        orders = [([1], 23, 2), ([3], 23, 4)]
        limits = {2: 6, 4: 6}
        self.assertEqual(still_attacking(before, after, orders, limits), orders[1:])
        del after[4]
        self.assertFalse(still_attacking(before, after, orders, limits))

    def test_confirm_withdrawal_requires_two_consecutive_samples(self):
        start = {1: [1, 0, 0, 0], 2: [1, 0, 7, 0]}
        away = {**start, 2: [1, 0, 8, 0]}
        far = {**start, 2: [1, 0, 9, 0]}
        pending = set()
        orders = [([1], 23, 2)]

        def step(a, b):
            return still_attacking(a, b, orders, {2: 6}, pending)

        self.assertEqual(step(start, away), orders)
        self.assertEqual(step(away, start), orders)
        self.assertEqual(step(start, away), orders)
        self.assertFalse(step(away, far))
        self.assertFalse(step(start, {1: start[1]}))

    def test_summary_rejects_duplicates_and_separates_responses(self):
        trial = {
            "frames": {"32": {"5": []}},
            "groups": [[1], [2], [5]],
            "checks": {
                "32": {"shots": 1},
                "160": {"lost": 0, "taken": 10, "first_shot": 8, "net": None},
            },
        }
        report = {
            "case": {"matchup": "TvZ", "retreat": False},
            "trials": {"rank": trial},
        }
        with patch("first_attack_results.verify", return_value="same"):
            with self.assertRaisesRegex(ValueError, "duplicate"):
                summarize([report, report])
            rows = summarize(
                [report, dict(report, case=dict(report["case"], press=True))]
            )
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0]["missing_enemy_at_end"], 1)

    def test_capture_includes_shield(self):
        obs = SimpleNamespace(raw_data=SimpleNamespace(units=lines()[0]))
        self.assertEqual(capture(obs, {1}), {1: [60, 0, 0, 0, None]})

    def test_guard_runs_in_reverse_order_and_rejects_divergence(self):
        args = SimpleNamespace(
            variants=False, guards=None, adaptive=False, compare_types=False
        )
        r = {
            "prefix": "a",
            "prediction": {},
            "choices": {},
            "groups": [],
            "initial": [],
            "checks": {160: {}},
        }
        with (
            patch("first_attack.trial", side_effect=[r, r, dict(r, prefix="b")]),
            patch("builtins.print"),
            self.assertRaisesRegex(ValueError, "different observation"),
        ):
            run(None, args, None, None, None, None)
        args.guards = SimpleNamespace(resolve=lambda: None)
        with (
            patch("first_attack.Guards") as adapter,
            patch(
                "first_attack.trial", side_effect=[r] * 5 + [dict(r, initial=[1])]
            ) as trial,
            patch("builtins.print"),
            self.assertRaisesRegex(ValueError, "did not reproduce"),
        ):
            run(None, args, None, None, None, None)
        self.assertEqual(
            [c.args[2] for c in trial.call_args_list], list(HANDOFF) + ["point"]
        )
        self.assertEqual(adapter.return_value.close.call_count, 6)
