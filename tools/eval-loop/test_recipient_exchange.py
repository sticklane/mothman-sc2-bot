import unittest
from copy import deepcopy
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from recipient_exchange import example
from scheduled_formation import first_repeat, run


def fixture():
    command = {"ability": 23, "target": 3, "units": [1, 2], "queued": False}
    frame = {1: [50, 0, 0, 0, 3], 2: [50, 0, 1, 0, None], 3: [30, 0, 3, 0, None]}
    frames = {t: deepcopy(frame) for t in range(0, 53, 4)}
    frames[8][1][1] = 8
    frames[20][3][0] = 20
    arm = {
        "commands": [[12, [command]]],
        "start_tick": 8,
        "frames": frames,
        "deaths": {},
        "ours": [1, 2],
        "theirs": [3],
        "prefix": "same",
    }
    trials = {k: deepcopy(arm) for k in ("hold", "all", "first")}
    for k in ("all", "first"):
        trials[k]["commands"][0][1][0]["units"] = [2]
    return {"recipients": True, "trials": trials, "scenario": "example"}


class RecipientTest(unittest.TestCase):
    def test_uses_pre_order_observation_and_relative_outcomes(self):
        data = fixture()
        data["trials"]["first"]["frames"][20].pop(3)
        result = example(data)
        self.assertEqual(result["relative"], 4)
        self.assertEqual(result["omitted"], [1])
        self.assertEqual(result["features"][0]["target_distance"], 3)
        self.assertEqual(result["features"][0]["target_hp"], 30)
        hold = result["outcomes"]["hold"]["16"]
        self.assertEqual(hold["first_cooldown_rise"], {1: 4})
        self.assertEqual(hold["net"], 10)
        self.assertIsNone(result["outcomes"]["first"]["16"]["net"])

    def test_local_geometry_uses_no_future_or_opponent_orders(self):
        data = fixture()
        expected = example(data)["features"]
        for arm in data["trials"].values():
            for t, units in arm["frames"].items():
                for u in units.values():
                    u[2], u[3] = 30 - u[3], 60 + u[2]
                units[3][4] = 2
                units[3][1] = 7
                if t > 4:
                    units[1][0] = 10
        self.assertEqual(example(data)["features"], expected)
        self.assertEqual(expected[0]["neighbors"][1]["position"], [3, 0])

    def test_cannot_change_earlier_command_or_another_unit(self):
        for mode in ("frame", "earlier", "target", "remove_all"):
            data = fixture()
            candidate = data["trials"]["first"]
            if mode == "frame":
                candidate["frames"][4][1][1] = 1
            elif mode == "earlier":
                candidate["commands"].insert(0, [8, []])
            elif mode == "target":
                candidate["commands"][0][1][0]["target"] = 4
            else:
                candidate["commands"] = []
            with self.assertRaises(ValueError):
                example(data)

    def test_no_opportunity_for_queue_or_same_selection(self):
        data = fixture()
        hold = data["trials"]["hold"]
        hold["commands"][0][1][0]["queued"] = True
        self.assertIsNone(first_repeat(hold))
        hold["commands"][0][1][0]["queued"] = False
        hold["frames"][4][2][4] = 3
        self.assertIsNone(first_repeat(hold))
        with self.assertRaisesRegex(ValueError, "unexplained"):
            example(data)

    def test_warmup_is_relative_to_the_observed_start(self):
        hold = fixture()["trials"]["hold"]
        hold["warmup"] = 8
        self.assertIsNone(first_repeat(hold))
        hold["commands"].append([16, hold["commands"][0][1]])
        self.assertEqual(first_repeat(hold), 16)

    def test_repeat_arm_schedule(self):
        args = SimpleNamespace(
            before=Path("control"), after=None, recipients=True, caps=[10, 20, 30]
        )
        seen = []

        def trial(rpc, args, units, guard, restart):
            self.assertFalse(guard.intercept_banelings)
            seen.append(guard.omit_at)
            return fixture()["trials"]["hold"]

        with (
            patch("scheduled_formation.ScheduledGuards"),
            patch("scheduled_formation.trial", trial),
        ):
            run(None, args, [], None)
        self.assertEqual(seen, [None, 12, "all", "all", 12, None])

    def test_dispatch_requires_acknowledgement(self):
        from rust_dispatch import _Dispatch

        runtime = _Dispatch(Mock())
        reply = {"request": [], "count": 0}
        with patch.object(runtime, "_exchange", return_value=reply):
            with self.assertRaisesRegex(RuntimeError, "confirm"):
                runtime.plan(4, [1], [], skip_duplicates=True)
            with self.assertRaisesRegex(ValueError, "one trial"):
                runtime.plan(4, [1], [], skip_duplicates=True, intercept_banelings=True)
            reply["skip_duplicates"] = True
            runtime.plan(4, [1], [], skip_duplicates=True)

    def test_held_out_labels_do_not_enter_fitting(self):
        from importlib.util import find_spec

        if not find_spec("numpy"):
            self.skipTest("needs numpy")
        from recipient_value import study

        rows = {}
        for i, group in enumerate(("a", "a", "b", "c")):
            row = example(fixture())
            row["formation"] = group
            row["outcomes"]["first"]["16"]["net"] += i
            row["features"][0]["hp"] += i
            rows[str(i)] = row
        baseline = study(rows, "16")
        self.assertEqual(baseline["formations"], 3)
        self.assertAlmostEqual(baseline["always_filter_once"], (0.5 + 2 + 3) / 3)
        rows["0"]["outcomes"]["first"]["16"]["net"] += 500
        revised = study(rows, "16")
        for i in (0, 1):
            self.assertEqual(
                baseline["cases"][i]["predicted"], revised["cases"][i]["predicted"]
            )
        rows["3"]["outcomes"]["first"]["16"]["net"] = None
        self.assertEqual(study(rows, "16")["excluded"]["unknown"], 1)
