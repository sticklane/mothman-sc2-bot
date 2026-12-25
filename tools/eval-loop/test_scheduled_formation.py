import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from scheduled_formation import roster, run


class FormationTest(unittest.TestCase):
    def test_same_types_must_be_visible_in_expected_counts(self):
        def actor(tag, owner, kind):
            return SimpleNamespace(owner=owner, tag=tag, unit_type=kind, display_type=1)

        units = [actor(1, 1, 48), actor(2, 2, 9), actor(3, 1, 18)]
        obs = SimpleNamespace(raw_data=SimpleNamespace(units=units))
        wave = [(1, 48, 0, 0), (2, 9, 0, 0)]
        self.assertEqual(roster(obs, wave), [[1], [2]])
        units[1].display_type = 2
        with self.assertRaises(ValueError):
            roster(obs, wave)
        units[1].display_type = 1
        units.append(actor(4, 1, 48))
        with self.assertRaises(ValueError):
            roster(obs, wave)

    def test_each_arm_restarts_in_reverse_order_and_rejects_changes(self):
        args = SimpleNamespace(
            before=Path("before"), after=Path("after"), caps=[100, 100, 200]
        )
        start = {"prefix": "start", "commands": []}
        with (
            patch("scheduled_formation.ScheduledGuards") as guard,
            patch("scheduled_formation.trial", return_value=start) as trial,
        ):
            run(None, args, [], None)
            self.assertEqual(
                [c.args[0].name for c in guard.call_args_list],
                ["before", "before", "after", "after", "before", "before"],
            )
            self.assertEqual(
                [c.args[-1] for c in trial.call_args_list], [False] + [True] * 5
            )
            self.assertEqual(guard.return_value.close.call_count, 6)
            trial.side_effect = [start, {"prefix": "other"}]
            with self.assertRaisesRegex(ValueError, "initial"):
                run(None, args, [], None)
            trial.side_effect = [start] * 3 + [{"prefix": "start", "commands": [1]}]
            with self.assertRaisesRegex(ValueError, "reproduce"):
                run(None, args, [], None)

    def test_compare_default_policies_without_intercept(self):
        args = SimpleNamespace(
            before=Path("before"),
            after=Path("after"),
            caps=[10, 10, 15],
            hold_only=True,
        )
        with (
            patch("scheduled_formation.ScheduledGuards") as guard,
            patch("scheduled_formation.trial", return_value={"prefix": "same"}),
        ):
            result = run(None, args, [], None)
            self.assertEqual(set(result), {"hold", "candidate"})
            self.assertEqual(
                [c.args[0].name for c in guard.call_args_list],
                ["before", "after", "after", "before"],
            )
            self.assertFalse(guard.return_value.intercept_banelings)

    def test_dispatch_requires_policy_confirmation(self):
        try:
            from rust_dispatch import _Dispatch
        except ModuleNotFoundError as error:
            self.skipTest(str(error))
        rust = _Dispatch(Mock())
        reply = {"request": [], "count": 0}
        with patch.object(rust, "_exchange", return_value=reply) as exchange:
            with self.assertRaisesRegex(RuntimeError, "confirm"):
                rust.plan(8, [1], [], intercept_banelings=True)
            reply["intercept_banelings"] = True
            self.assertEqual(rust.plan(8, [1], [], intercept_banelings=True), [])
            self.assertTrue(exchange.call_args.args[0]["intercept_banelings"])
            with self.assertRaisesRegex(RuntimeError, "confirm"):
                rust.plan(8, [1], [])
