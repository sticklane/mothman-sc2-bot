import unittest
from importlib.util import find_spec
from unittest.mock import patch

from expansion_advisor import orders, window
from expansion_raid import scenario
from worker_risk import examples, features, on_drills, outcome, train_model


class ExpansionAdvisorTest(unittest.TestCase):
    def test_blast_variants_keep_miners_and_rescue_timing(self):
        fixed = [w for w in scenario("line")["front"] if w["ally"]]
        for case in (
            "blast",
            "blast-side",
            "blast-inside",
            "blast-split",
            "blast-mixed",
        ):
            front = scenario(case)["front"]
            self.assertEqual(fixed, [w for w in front if w["ally"]])
            self.assertEqual(
                sum(w["count"] for w in front if w["kind"] == 9),
                3 if case == "blast-mixed" else 5,
            )

    def test_screen_and_pincer_hold_the_zergling_start_constant(self):
        screen = scenario("blast-screen")["front"]
        pincer = scenario("blast-pincer")["front"]
        self.assertEqual(screen[:-1], pincer[:-1])
        self.assertEqual(screen[-2]["kind"], 105)
        self.assertEqual(screen[-1]["kind"], 9)
        self.assertEqual(screen[-1]["count"], pincer[-1]["count"])
        self.assertNotEqual(screen[-1]["dx"], pincer[-1]["dx"])
        self.assertEqual(scenario("blast-escort")["front"][:-1], screen)

    def test_visibility_gather_and_later_positions(self):
        sites = {1: [(0, (0, 0)), (12, (30, 0))], 2: [(0, (100, 0))]}
        worker = [10, False, 45, 30, 1]
        bane = [20, True, 9, 30, 2]
        gather = {"code": 1, "tags": [10], "target": 99, "ability": 3666}
        frame = {
            "tick": 184,
            "units": [worker, bane],
            "enemy_cells": [[20, 1]],
            "commands": [gather, dict(gather, ability=23, target=20)],
        }
        frames = {184: frame}

        def forecast():
            return next(
                window(184, frames, sites, orders(frames.values()), {10}, set())
            )

        hidden = forecast()
        self.assertFalse(hidden["nearby"])
        self.assertIsNone(hidden["neighborhood"])
        self.assertIsNone(hidden["actual"])
        self.assertEqual(hidden["spatial"], {})
        frame["enemy_cells"] = [[20, 2]]
        seen = forecast()
        self.assertEqual(seen["contact"][0], "baneling")
        self.assertEqual(seen["neighborhood"]["types"], {"baneling": 1})
        self.assertEqual(seen["previous"], "unknown")
        minerals = orders(frames.values(), minerals={99})
        labeled = next(
            window(
                184,
                frames,
                sites,
                orders(frames.values()),
                {10},
                set(),
                worker_commands=minerals,
            )
        )
        self.assertEqual(labeled["worker_command"]["actual"], "mineral")
        self.assertEqual(labeled["actual"], "target")
        self.assertEqual(seen["actual"], "target")
        frames[424] = {"tick": 424, "units": [[10, False, 45, 1, 0]], "commands": []}
        later = forecast()
        self.assertEqual(later["zone"], "own base 2")
        self.assertEqual(later["spatial"]["arrival"]["actual"], "own base 1")
        self.assertEqual(later | {"spatial": {}}, seen)


class WorkerRiskTest(unittest.TestCase):
    def test_no_survival_credit_for_censored_or_already_dead_units(self):
        self.assertIsNone(outcome(100, 339, None))
        self.assertIsNone(outcome(100, 500, 100))
        self.assertTrue(outcome(100, 500, 340))
        self.assertFalse(outcome(100, 500, 341))
        self.assertFalse(outcome(100, 500, None))

    def test_death_without_order_or_later_position(self):
        data = {
            "units": {
                "1": [1, 0, "CommandCenter", 0, 0, None, []],
                "2": [2, 0, "Hatchery", 100, 0, None, []],
                "3": [1, 0, "SCV", 2, 1, 250, []],
                "4": [2, 0, "Baneling", 5, 1, None, []],
            },
            "positions": [(240, 3, 2, 1), (240, 4, 5, 1)],
            "events": [(250, "kill", 2, 4, 3, 2, 1, None)],
        }
        group = [(1, "TvZ", "train", 500)]
        with patch("worker_risk.pro_games", return_value=[("abc", group, data, None)]):
            (row,) = examples(None)
            self.assertEqual(row[2][3], "baneling")
            self.assertTrue(row[-1])
            data["units"]["3"][5] = 240
            self.assertEqual(list(examples(None)), [])

    def test_first_observation_only_and_disjoint_games(self):
        weights = {"terms": [], "bias": 0}
        model = {"train_games": ["a"], "risk": weights, "distance": weights}
        row = {
            "tick": 184,
            "zone": "own base 2",
            "tag": 1,
            "role": "miner",
            "unit": "scv",
            "contact": ["baneling", 2, 3, 2],
            "killed": True,
        }
        game = {
            "replay": "b",
            "case": "blast",
            "start": 184,
            "matchup": "TvZ",
            "samples": [
                row,
                row | {"tick": 276},
                row | {"role": "guard"},
                row | {"contact": [None, 6, 3, 0]},
            ],
        }
        self.assertEqual(on_drills(model, [game])["scores"]["risk"]["samples"], 1)
        with self.assertRaises(ValueError):
            on_drills(model, [game, game])
        with self.assertRaises(ValueError):
            on_drills(model, [game | {"replay": "a"}])

    @unittest.skipUnless(find_spec("torch"), "training requires torch")
    def test_validation_labels_never_enter_fit(self):
        near = features("TvZ", "scv", ("baneling", 0, 2, 2))
        far = features("TvZ", "scv", ("baneling", 5, 2, 2))
        train = [("train", "a", near, True), ("train", "a", far, False)]

        def fit(killed):
            return train_model(train + [("validation", "b", near, killed)])

        self.assertEqual(fit(True)["risk"], fit(False)["risk"])
        self.assertGreater(fit(True)["validation"]["risk"]["expected"], 0.5)
