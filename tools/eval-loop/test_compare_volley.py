import unittest
from copy import deepcopy
from unittest.mock import patch

from compare_volley import compare, counters, divergence
from first_attack import checkpoints


def trial():
    def frame(tag):
        return {"1": [45, 3, 0, 0, tag], "2": [35, 0, 2, 0, 0], "3": [30, 0, 3, 0, 0]}

    def command(t, target):
        return [t, [{"units": [1], "queued": False, "ability": 23, "target": target}]]

    return {
        "prefix": "same",
        "prediction": {},
        "groups": [[1], [2], [3]],
        "choices": {},
        "frames": {"0": frame(2), "4": frame(3), "8": frame(2)},
        "controller": [command(8, 3), command(12, 2)],
        "deaths": {},
        "checks": {"8": {"kills": 0, "lost": 0, "shots": 0, "taken": 0}},
    }


class VolleyComparisonTest(unittest.TestCase):
    def test_scheduled_horizon(self):
        self.assertEqual(checkpoints(False, True), {4, 32, 80, 160, 240, 480})

    def test_only_observed_switches_count(self):
        r = trial()
        c = counters("TvZ", r)
        self.assertEqual((c["switches"], c["reversals"]), (2, 1))
        r["frames"]["8"]["1"][4] = 3
        c = counters("TvZ", r)
        self.assertEqual((c["switches"], c["unconfirmed"], c["reversals"]), (1, 1, 0))

    def test_identical_observations_include_decision_tick(self):
        a, b = trial(), trial()
        self.assertIsNone(divergence(a, b))
        b["controller"].pop()
        self.assertEqual(divergence(a, b), 4)
        b["frames"]["4"]["1"][0] = 20
        with self.assertRaisesRegex(ValueError, "observations"):
            divergence(a, b)

    def test_reject_different_command_budget(self):
        base = {
            "a": {
                "case": {"matchup": "TvZ", "caps": [10, 10, 50]},
                "map_sha256": "x",
                "model_sha256": "m",
                "data_sha256": "d",
                "dispatcher_sha256": "a",
                "build": 42,
                "trials": {"native": trial()},
            }
        }
        other = deepcopy(base)
        with patch("compare_volley.summarize"):
            self.assertEqual(
                compare(base, other, "native")["totals"]["TvZ"]["pairs"]["changed"], 0
            )
            other["a"]["case"]["caps"][2] = 100
            with self.assertRaisesRegex(ValueError, "caps"):
                compare(base, other, "native")
