import unittest
from importlib.util import find_spec
from unittest.mock import patch

import vision_forecast as forecast


def unit(name, x, *, enemy=0, ready=True, building=False, air=False):
    return [1, enemy, name, x, 10.5, building, air, ready, 40, 40]


def example(game, label, split="train"):
    return {
        "key": [game, 1, 1],
        "split": split,
        "lost": label,
        "threat": "Marine",
        "busy": True,
        "tracker": [0.5],
        "sample": [{}, {}],
        "current": forecast.local(
            [unit("Drone", 11), unit("Marine", 15, enemy=1)], (10, 10)
        ),
        "prior": forecast.local([], (10, 10)),
    }


class ForecastTests(unittest.TestCase):
    def test_local_excludes_scouts_and_unfinished_buildings(self):
        units = [
            unit("Drone", 12),
            unit("Larva", 14),
            unit("Overlord", 7),
            unit("ChangelingZealot", 7, enemy=1),
            unit("Marine", 15, enemy=1),
            unit("Bunker", 18, building=True, enemy=1, ready=False),
            unit("SpineCrawler", 19, building=True),
            unit("Queen", 48),
        ]
        site = forecast.local(units, (10, 10))
        self.assertEqual(site["workers"], 1)
        self.assertEqual(site["ours"]["types"], {})
        self.assertEqual(site["theirs"]["types"], {"Marine": 1})
        self.assertEqual(site["theirs"]["worker_distance"], 3)
        self.assertEqual(site["static"], [["SpineCrawler"], []])

    def test_shared_contact_does_not_count_twice(self):
        first = unit("Hatchery", 10.5, building=True)
        second = unit("Lair", 35.5, building=True)
        mixed = [
            first,
            second,
            unit("Marine", 23, enemy=1),
            unit("Marauder", 25, enemy=1),
        ]
        self.assertFalse(forecast.other_sites(mixed, (10, 10)))
        mixed.append(unit("Marine", 12, enemy=1))
        self.assertFalse(forecast.other_sites(mixed, (10, 10)))
        mixed.append(unit("Medivac", 38, enemy=1, air=True))
        self.assertEqual(
            forecast.other_sites(mixed, (10, 10)),
            [{"xy": [35, 10], "types": {"Medivac": 1}}],
        )
        for hall in [
            unit("CommandCenterFlying", 35.5, building=True, air=True),
            unit("Hatchery", 35.5, building=True, ready=False),
        ]:
            self.assertFalse(forecast.other_sites([first, hall, *mixed[2:]], (10, 10)))

    def test_hall_loss_is_local_and_future_only(self):
        events = [
            [t, 1, "Lair", 10, 10, "Marine", True] for t in (90, 100, 101, 772, 773)
        ]
        events.extend(
            [
                [110, 1, "Hatchery", 10, 18],
                [120, 2, "CommandCenter", 10, 10],
                [150, 1, "CommandCenterFlying", 10, 10],
            ]
        )
        self.assertEqual(forecast.hall_deaths(events, 1, 100, [10, 10]), [101, 772])
        site = forecast.local([unit("Lair", 10.5, building=True)], (10, 10))
        self.assertTrue(site["hall"])
        r = dict(example("z", 0), xy=[10, 10], hit=0, result=1, hall_deaths=[101])
        report = forecast.impact([r, r, dict(r, hit=1, hall_deaths=[703])])
        self.assertEqual(report["hall_deaths"], 2)
        self.assertEqual(report["without_worker_loss"], 1)
        self.assertEqual(report["in_wins"], 1)

    def test_masked_inputs_and_outcome_independence(self):
        row = example("a", 0)
        base, workers, full = [forecast.inputs(row, arm) for arm in forecast.ARMS]
        self.assertEqual(len(base), len(full))
        self.assertEqual(len(workers), len(full))
        self.assertFalse(any(base[1:]))
        self.assertTrue(any(workers[1:]))
        self.assertNotEqual(workers, full)
        self.assertEqual(forecast.inputs(dict(row, lost=17), "vision"), full)
        self.assertEqual(forecast.coverage([row])["visible_despite_empty"], 1)

    def test_score_unseen_replays_without_refitting(self):
        if find_spec("torch") is None:
            self.skipTest("offline training requires torch")
        original = [
            dict(
                example(game, label, split),
                mid=i,
                tracker=[0.0] * len(forecast.risk.FEATURES),
                hall_deaths=[150] if label else [],
            )
            for i, (game, label, split) in enumerate(
                (("a", 0, "train"), ("b", 1, "train"), ("c", 1, "validation"))
            )
        ]
        report = forecast.compare(original, [7])
        report.update(
            halls=forecast.compare(original, [7], "hall_deaths"),
            build=forecast.risk.ARENA_BUILD,
            features=forecast.input_names(),
            inputs_sha256=forecast.digest(original),
            horizon=forecast.risk.WINDOW,
            lookback=forecast.LOOKBACK,
        )
        fresh = dict(original[-1], mid=9, key=["new", 1, 4])
        fresh["current"] = dict(fresh["current"], hall=True)
        with patch.object(forecast.risk, "fit", side_effect=AssertionError):
            sample = forecast.unseen([*original, fresh], report, original)
            self.assertEqual(sample["games"], [9])
            for arm in forecast.ARMS:
                self.assertAlmostEqual(
                    sample["lost"]["game_brier"][arm],
                    report["summary"]["all"]["game_brier"][arm],
                    places=6,
                )
            with self.assertRaisesRegex(ValueError, "no new"):
                forecast.unseen(
                    [dict(fresh, mid=0), dict(fresh, key=["b", 1, 1])], report, original
                )
            with self.assertRaisesRegex(ValueError, "mismatched"):
                forecast.unseen([fresh], report, original[:-1])

    def test_compare_equal_fit_budgets_and_game_weighting(self):
        try:
            import torch
        except ImportError:
            self.skipTest("offline evaluation requires torch")
        rows = [
            example("a", 0),
            example("b", 1),
            example("c", 0, "validation"),
            example("c", 0, "validation"),
            example("d", 1, "validation"),
        ]
        calls = []

        def fit(x, y, v, *, seed):
            calls.append((x.size(), y.tolist(), v.size(), seed))
            return torch.zeros(len(v)), {}

        with patch.object(forecast.risk, "fit", side_effect=fit):
            report = forecast.compare(rows, [7])
        self.assertEqual(calls, [calls[0]] * 3)
        self.assertEqual(calls[0][1], [0, 1])
        overall = report["summary"]["all"]
        self.assertEqual(overall["game_brier"]["tracker"], 0.5)
        self.assertAlmostEqual(overall["window_brier"]["tracker"], 1 / 3)
        with self.assertRaisesRegex(ValueError, "overlapping"):
            forecast.compare(rows + [example("c", 1)], [7])
