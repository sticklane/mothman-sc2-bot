import json
import tempfile
import unittest
from importlib.util import find_spec
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from worker_choice import ACTIONS, BUILD, HORIZON, RELEASE, STEP, follow_up, run
from worker_outcomes import check_orders, compare, paired, recovery


def example(pursuit, name="a", lost=3):
    orders = {
        "attack": [[[1], 23, [2, 2]]],
        "target": [[[1], 23, 2]],
        "mineral": [[[1], 3666, 3]],
        "move": [[[1], 16, [4, 4]]],
        "mine": [],
    }
    queues = {
        "target": [[23, 2]],
        "attack": [[23, 2], [23, 0]],
        "move": [[16, 0]],
        "mineral": [[295, 3]],
        "mine": [[296, 9]],
    }
    return {
        "status": "verified",
        "build": BUILD,
        "case": {"resume": 48, "pull": 1, "pursue": pursuit},
        "map_sha256": name,
        "context": {
            "selected": [1],
            "slots": {"1": 3},
            "prefix": [name] * (RELEASE // STEP),
            "positions": {"1": [45, 1, 1], "2": [105, 2, 2], "3": [341, 4, 4]},
            "orders": orders,
        },
        "results": {
            k: {
                "states": ["seen"] * (HORIZON // STEP),
                "pursuit": [[16]] if pursuit else [],
                "steps": {
                    str(HORIZON): {
                        "lost": lost if k == "target" else 0,
                        "minerals": 70,
                        "mining": 1,
                        "hall_hp": 1500,
                    }
                },
                "losses": dict.fromkeys(range(lost if k == "target" else 0), 12),
                "first_orders": {"1": queues[k]},
            }
            for k in ACTIONS
        },
    }


class ChoiceTest(unittest.TestCase):
    def test_reverse_repeat_checks_prefix_and_future(self):
        calls = []

        def play(rpc, args, action, restart):
            calls.append((action, restart))
            return {"prefix": [1]}, {"result": action}

        with patch("worker_choice.play", side_effect=play):
            run(None, None)
        self.assertEqual([a for a, _ in calls], [*ACTIONS, *reversed(ACTIONS)])
        self.assertEqual([r for _, r in calls], [False] + [True] * (len(calls) - 1))
        initial = ({"prefix": [1]}, {"result": 0})
        with (
            patch(
                "worker_choice.play",
                side_effect=[initial, ({"prefix": [2]}, initial[1])],
            ),
            self.assertRaisesRegex(RuntimeError, "different initial"),
        ):
            run(None, None)
        with (
            patch(
                "worker_choice.play",
                side_effect=[initial] * len(ACTIONS) + [(initial[0], {"result": 1})],
            ),
            self.assertRaisesRegex(RuntimeError, "failed to reproduce"),
        ):
            run(None, None)

    def test_local_counterattack_ends_when_raiders_leave(self):
        def unit(tag, x):
            return SimpleNamespace(tag=tag, pos=SimpleNamespace(x=x, y=0))

        group = ([1, 2], {1: 77, 2: 78}, {2: unit(2, 6)})
        raiders = [unit(4, 10), unit(5, 8)]
        self.assertEqual(follow_up(*group, raiders, (0, 0), None), (5, [([2], 23, 5)]))
        self.assertEqual(follow_up(*group, raiders, (0, 0), 5), (5, []))
        self.assertEqual(follow_up(*group, raiders[:1], (0, 0), 5), (4, [([2], 23, 4)]))
        self.assertEqual(
            follow_up(*group, [unit(4, 13)], (0, 0), 4), (None, [([2], 3666, 78)])
        )

    def test_recovery_requires_matching_states_through_decision(self):
        a, b = [(example(False), example(True)) for _ in range(2)]
        for row in b:
            row["case"]["defend"] = True
        b[1]["results"]["move"]["states"][12] = "after"
        self.assertEqual(recovery([a], [b])["attacks_per_order"], 2)
        b[1]["results"]["move"]["states"][11] = "before"
        with self.assertRaisesRegex(ValueError, "diverged"):
            recovery([a], [b])

    def test_attack_move_needs_point_queue(self):
        row = example(False)
        result = row["results"]["attack"]
        check_orders(row["context"], "attack", result)
        result["first_orders"]["1"].pop()
        with self.assertRaisesRegex(ValueError, "missing"):
            check_orders(row["context"], "attack", result)

    def test_require_both_attacks_and_an_identical_start(self):
        with tempfile.TemporaryDirectory() as folder:
            a, b = [Path(folder) / f for f in ("one", "two")]
            a.write_text(json.dumps(example(False)))
            b.write_text(json.dumps(example(True)))
            self.assertEqual(len(paired([a, b])), 1)
            for paths in ([a], [a, a, b], []):
                with self.assertRaises(ValueError):
                    paired(paths)
            for key in ("status", "context", "results"):
                bad = example(True)
                if key == "status":
                    bad[key] = "partial"
                elif key == "context":
                    bad[key]["positions"]["1"][1] = 3
                else:
                    bad[key]["move"]["states"].pop()
                b.write_text(json.dumps(bad))
                with self.assertRaises(ValueError):
                    paired([a, b])

    @unittest.skipUnless(find_spec("numpy"), "fitting requires numpy")
    def test_held_out_losses_cannot_change_suggestions(self):
        train = [(example(False), example(True))]
        risk = {"context": {"bias": 0, "terms": []}}
        with self.assertRaisesRegex(ValueError, "separate map"):
            compare(train, train, risk)

        def score(lost):
            return compare(
                train, [(example(False, "b", lost), example(True, "b", lost))], risk
            )

        a, b = score(0), score(1)
        self.assertEqual(a["models"], b["models"])
        self.assertEqual(a["cases"][0]["chosen"], b["cases"][0]["chosen"])
        self.assertNotEqual(a["totals"]["target"], b["totals"]["target"])
