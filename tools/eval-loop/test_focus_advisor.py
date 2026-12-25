import json
import unittest
from importlib.util import find_spec
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace

from duel_advisor import before_next_input, classified, sample_windows
from focus_advisor import assessments, compare, features, fit, frozen, predict, samples
from focus_drills import evaluate
from focus_features import history, past_orders
from native_opening import sha256


def situation(direct=True, actor="Zealot", victim="Zergling"):
    data = {
        "units": {
            1: [1, 0, "Nexus", 0, 0, None, []],
            2: [2, 0, "Hatchery", 100, 0, None, []],
            3: [1, 0, actor, 10, 10, None, []],
            4: [2, 0, victim, 20, 10, None, []],
        },
        "positions": [
            (240, 3, 30, 1),
            (240, 4, 31, 1),
            (480, 3, 95 if direct else 4, 1),
        ],
    }
    future = (
        (250, 1, [3], "target", 4, None)
        if direct
        else (320, 1, [3, 5], "attack", None, (90, 2))
    )
    orders = [(130, 1, [3, 5], "move", None, (40, 1)), future]
    return list(samples(data, orders, 1, "PvZ", 500, "train", "replay"))


class FocusTest(unittest.TestCase):
    def test_no_future_features(self):
        a, b = situation(), situation(False)
        self.assertEqual((a[0][4], b[0][4]), ("target", "attack"))
        self.assertEqual(features(a, True), features(b, True))
        self.assertEqual(a[0][6][:6], (0, 0, 1, 1, 1, 0))
        self.assertEqual(a[0][6][6:8], ("move", 2))
        self.assertEqual(situation(victim="Mutalisk"), [])

    def test_history_cutoff_and_ownership(self):
        log = [[100, 23, 1, [1, 2], 8], [104, 16, 1, [1], [0, 1]], [101, 23, 2, [1], 8]]
        actions = list(classified(log, lambda tick: {8}))
        actions.append((101, 2, [1], "attack", None, None))
        h = history(actions, 1)
        self.assertEqual(past_orders(h[1], 99)[0], "unknown")
        self.assertEqual(past_orders(h[1], 103)[:2], ("target", 2))
        self.assertEqual(past_orders(h[1], 104)[0], "move")
        self.assertEqual(past_orders(h[2], 436)[0], "unknown")

    def test_only_actors_selected_before_the_observation(self):
        log = [
            [4, 3687, 1, [1, 2], [9, 0]],
            [4, 1442, 1, [2, 3], [8, 0]],
            [8, 3687, 3, [5], [5, 0]],
            [12, 23, 1, [6], [4, 0]],
            [16, 3687, 1, [1], [3, 0]],
        ]
        actions = list(classified(log, lambda tick: {}))
        self.assertEqual(
            list(sample_windows(actions, 4, 104, 4, "blink")), [(8, {1, 2, 3})]
        )
        self.assertEqual(
            list(sample_windows(actions, 4, 188, 4, None)), [(4, None), (96, None)]
        )

    def test_grouping(self):
        a = situation()[0]
        b = [*a]
        b[9] = 6
        c = [*a]
        c[7] = 2
        scores = assessments([a, b, c], [0.8, 0.4, 0.2])
        self.assertEqual(scores["player_loops"]["samples"], 2)
        self.assertAlmostEqual(scores["player_loops"]["expected"], 0.8)
        b[4] = "attack"
        scores = assessments([a, b, c], [0.8, 0.4, 0.2])
        self.assertEqual(scores["units"]["samples"], 3)
        self.assertEqual(scores["player_loops"]["samples"], 1)
        self.assertEqual(scores["mixed_loops"], 1)

    def test_leakage_and_duplicates(self):
        with self.assertRaisesRegex(ValueError, "training replay"):
            compare(situation(), {}, {"contact": True, "train_games": ["replay"]})
        with self.assertRaisesRegex(ValueError, "duplicate"):
            evaluate([({"replay": "a"}, [])] * 2, {}, {})

    def test_pre_input_observation_and_censoring(self):
        frames = {
            t: {3: SimpleNamespace(weapon_cooldown=0, unit_type=1)}
            for t in range(0, 49, 4)
        }

        def result(t):
            return before_next_input(
                frames, [(0, 23, 4, False), (t, 23, 5, False)], 0, 3, 4
            )["result"]

        self.assertEqual(result(52), "no reset")
        frames[8][3].weapon_cooldown = 10
        self.assertEqual(result(8), "fired")
        self.assertEqual(result(4), "new input")
        for dest, selection in ((4, "repeat"), (5, "switch")):
            event = before_next_input(frames, [(4, 23, dest, True)], 0, 3, 4, 4)
            self.assertEqual(event["selection"], selection)
            self.assertTrue(event["queued"])
        del frames[4]
        self.assertEqual(result(8), "incomplete")

    def test_frozen_weights(self):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            path = root / "motion.json"
            path.write_text("{}")
            (root / "validation.json").write_text(
                json.dumps(
                    {
                        "baseline_sha256": sha256(path),
                        "weights": {"context": sha256(path)},
                    }
                )
            )
            (root / "context.json").write_text('{"different":true}')
            with self.assertRaisesRegex(ValueError, "specialist"):
                frozen(root, path)
            path.write_text("[]")
            with self.assertRaisesRegex(ValueError, "motion"):
                frozen(root, path)

    @unittest.skipUnless(find_spec("torch"), "training environment only")
    def test_reload(self):
        rows = situation() + situation(False)
        model = fit(rows)
        probabilities = predict(model, rows)
        self.assertEqual(probabilities, predict(json.loads(json.dumps(model)), rows))
        self.assertAlmostEqual(*probabilities)
        rows[0][0] = "drill"
        with self.assertRaisesRegex(ValueError, "training pro"):
            fit(rows)
