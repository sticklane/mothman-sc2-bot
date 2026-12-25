import unittest
from copy import deepcopy
from unittest.mock import patch

from branch_drill import STEP
from motion_opening import observations
from rally_drill import END, LINE, MEET, POLICIES, QUIET, fallback, joined, point_order
from rally_results import (
    compare,
    decision,
    inputs,
    outcome,
    prior,
    quick_replacement,
    validate,
)
from volley_choice import measure


def command(tags, ability=16, point=MEET):
    return dict(point_order(tags, ability, point), queued=False, target=0)


def fixture():
    start = {
        1: [40, 0, 88, 86],
        2: [40, 0, 84, 86],
        3: [40, 0, 90, 86],
        4: [400, 0, 74, 86],
    }
    frames = {t: deepcopy(start) for t in range(0, END + STEP, STEP)}
    del frames[END][3]
    base = {
        "trigger": None,
        "retake": None,
        "prefix": "initial",
        "spawns": [[0, 0], [100, 0]],
        "line": [1],
        "reserve": [2],
        "foes": [3],
        "objective": 4,
        "deaths": {},
        "commands": [],
        "frames": {
            str(t): {str(k): v for k, v in f.items()} for t, f in frames.items()
        },
        "kinds": {"1": 1, "2": 1, "3": 2},
        "checks": {str(END): measure(frames, {}, [1, 2], [3], None)},
    }
    trials = {k: deepcopy(base) for k in POLICIES}
    for arm in ("volley", "retake"):
        trials[arm]["trigger"] = STEP
        trials[arm]["commands"] = [[3 * STEP, [command([1])]]]
    trials["retake"]["retake"] = 2 * STEP
    trials["retake"]["commands"].append([4 * STEP, [command([1], 23, LINE)]])
    return trials


class RallyTest(unittest.TestCase):
    def test_wait_for_volley_or_loss(self):
        self.assertFalse(fallback("hold", 2, {1, 2}, True))
        self.assertFalse(fallback("volley", 3, {1}, True))
        self.assertTrue(fallback("retake", 4, {1, 2}, False))
        self.assertFalse(fallback("loss", 2, {1, 2}, False))
        self.assertTrue(fallback("loss", 2, set(), True))

    def test_support_distance(self):
        frame = {k: [0, 0, k, 0] for k in range(8)}
        self.assertFalse(joined([0], [], frame))
        self.assertFalse(joined([], [1], frame))
        self.assertTrue(joined([0], [4, 5], frame))
        self.assertFalse(joined([0], [4, 5, 6], frame))

    def test_orders_only_before_observation(self):
        old = command([1], 23, (80, 86))
        recent = command([1], 23, LINE)
        now = command([1])
        tick = 100
        commands = [
            [2 * STEP, [old]],
            [2 * STEP + tick - STEP, [recent]],
            [2 * STEP + tick, [now]],
        ]
        self.assertFalse(prior(commands[:1], tick))
        prev = prior(commands, tick)
        self.assertEqual(prev, {1: ("attack", LINE)})
        (row,) = observations(
            "PvZ", ((0, 86), (100, 86)), [(1, "Stalker", (85, 86))], [], previous=prev
        )
        self.assertEqual(row[2][2], "attack")
        self.assertEqual(row[3][5:8], (True, 0.03, 0))

    def test_only_line_votes(self):
        base = fixture()["hold"]
        with patch(
            "rally_results.predict", side_effect=[[("move", "far")], [("back",)]]
        ) as predict:
            choice, votes = decision(
                inputs("PvZ", base, STEP, {1: "Stalker", 2: "Roach"}), {}, {}
            )
            self.assertEqual((choice, votes), ("volley", [("move", "back")]))
            self.assertEqual(len(predict.call_args.args[1]), 1)
        self.assertEqual(decision([], {}, {}), ("hold", []))

    def test_unknown_enemy_and_survival(self):
        r = fixture()["hold"]
        self.assertEqual(outcome(r)["unobserved"], 1)
        self.assertEqual(outcome(r)["cleared"], 0)
        self.assertEqual(outcome(r)["line_present"], 1)

    def test_paired_decisions(self):
        trials = fixture()
        validate(trials, 0)
        with self.assertRaisesRegex(ValueError, "early return"):
            validate(trials, 2 * STEP)
        trials["retake"]["commands"][-1][1][0]["queued"] = True
        with self.assertRaisesRegex(ValueError, "missing scheduled"):
            validate(trials, 0)
        trials["retake"] = deepcopy(trials["volley"])
        validate(trials, 0)
        trials["loss"]["frames"]["0"]["1"][0] = 9
        with self.assertRaisesRegex(ValueError, "untriggered"):
            validate(trials, 0)

    def test_return_after_quiet(self):
        trials = fixture()
        r = trials["retake"]
        r["retake"] = QUIET
        r["commands"][-1][0] = QUIET + 2 * STEP
        with self.assertRaisesRegex(ValueError, "early return"):
            validate(trials, 0, "quiet")
        for arm in trials.values():
            for tick in range(STEP, QUIET + STEP, STEP):
                del arm["frames"][str(tick)]["3"]
        validate(trials, 0, "quiet")
        self.assertFalse(quick_replacement(r))
        c = command([2], 23)
        c["target"] = 3
        r["commands"].append([QUIET + 4 * STEP, [c]])
        self.assertFalse(quick_replacement(r))
        c["units"] = [1]
        self.assertTrue(quick_replacement(r))
        r["commands"][-1][0] += STEP
        self.assertFalse(quick_replacement(r))

    def test_mismatched_prefix(self):
        trials = fixture()
        trials["retake"]["commands"][0][1][0]["x"] += 1
        with self.assertRaisesRegex(ValueError, "earlier commands"):
            validate(trials, 0)
        trials = fixture()
        trials["volley"]["frames"][str(STEP)]["1"][0] = 20
        with self.assertRaisesRegex(ValueError, "observations differ"):
            validate(trials, 0)

    def test_duplicate_and_visibility(self):
        report = {
            "case": {"delay": 0, "matchup": "PvZ", "caps": [1, 2, 3], "reveal": False},
            "build": 1,
            "map_sha256": "map",
            "dispatcher_sha256": "dispatch",
            "data_sha256": "data",
            "trials": fixture(),
        }
        weights = {"contact": True, "spawn_only": True, "train_games": ["a"]}
        other = deepcopy(report)
        with patch("rally_results.decision", return_value=("volley", [])):
            with self.assertRaisesRegex(ValueError, "duplicate"):
                compare([report, other], {1: "Stalker", 2: "Roach"}, weights, weights)
            other["case"]["reveal"] = True
            with self.assertRaisesRegex(ValueError, "visibility"):
                compare([report, other], {1: "Stalker", 2: "Roach"}, weights, weights)
