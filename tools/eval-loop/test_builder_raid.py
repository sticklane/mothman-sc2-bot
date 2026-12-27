import unittest
from functools import partial
from pathlib import Path
from unittest.mock import patch

from builder_raid import (
    LIMIT,
    LONG_CASES,
    REINFORCED,
    check_births,
    main,
    review,
    scenario,
    support_gathers,
)


class TestBuilderRaid(unittest.TestCase):
    def test_support_repeats_follow_workers_across_groups_and_accepted_orders(self):
        gather = {"code": 1, "source": 7, "ability": 3666, "tags": [1, 2], "target": 9}
        move = {"code": 1, "source": 2, "ability": 16, "tags": [2]}
        samples = [
            {"tick": 4, "commands": [gather]},
            {"tick": 8, "commands": [move, gather | {"code": 0, "target": 10}]},
            {"tick": 12, "commands": [gather]},
            {"tick": 16, "commands": [gather | {"target": 10}]},
            {"tick": 28, "commands": [gather | {"target": 10}]},
        ]
        self.assertEqual(
            support_gathers(samples),
            {
                "workers_redirected": 2,
                "support_gather_assignments": 8,
                "same_patch_repeats_within_8_loops": 1,
            },
        )

    def test_case_specs_keep_followup_and_guest_fallback(self):
        first = scenario("first")
        self.assertEqual(
            scenario("auto"), first | {"focus": False, "worker_first": False}
        )
        for name, counts in {
            "first": [1, 1, 1],
            "main": [2, 1, 1],
            "inside": [2, 1, 1],
            "flank": [1, 1, 1, 1],
            "pair": [2, 1, 1],
        }.items():
            with self.subTest(case=name):
                spec = scenario(name)
                self.assertEqual([w["count"] for w in spec["waves"]], counts)
                self.assertEqual([w["tick"] for w in spec["waves"][-2:]], [3912, 4016])
                self.assertEqual(
                    spec["natural"],
                    [125.5, 43.5] if name in ("main", "inside") else [95.5, 50.5],
                )
        self.assertEqual(scenario("main")["waves"][0]["dy"], -9.5)
        self.assertEqual(scenario("inside")["waves"][0]["dy"], -4.5)
        self.assertEqual(scenario("flank")["waves"][1]["tick"], 2960)

    def test_tracker_births_require_exact_wave_timing_type_and_count(self):
        spec = scenario("main")
        start = [
            (2882, 2, "Reaper", 118, 39),
            (2882, 2, "Reaper", 118, 38),
            (3914, 2, "Reaper", 103, 62),
        ]
        last = (4018, 2, "Reaper", 106, 61)
        check_births(start + [last, (4000, 1, "Marine", 124, 48)], spec, 2)
        for births in (
            start,
            start + [last, last],
            start + [(4016, 2, "Reaper", 106, 61)],
            start + [(4018, 2, "Reaper", 118, 61)],
            start + [(4018, 2, "Marine", 106, 61)],
        ):
            with (
                self.subTest(births=births),
                self.assertRaisesRegex(ValueError, "guest raid birth"),
            ):
                check_births(births, spec, 2)

    @patch("builder_raid.checked_front")
    def test_review_requires_support_and_separates_sides(self, checked):
        host = {
            "player_id": 2,
            "support_tech": {},
            "wait_for_support": True,
            "score": {"collected_minerals": 3210.0, "collected_vespene": 200.0},
            "stats": {"charged_events": 42},
            "shadow": {"first_difference": {"tick": 2700}},
        }
        game = {
            "born": [
                (2882, 1, "Reaper", 106, 61),
                (3914, 1, "Reaper", 103, 62),
                (4018, 1, "Reaper", 106, 61),
            ],
            "kills": [
                (3025, 2, "SCV"),
                (3842, 2, "Marine"),
                (4100, 1, "Reaper"),
                (4110, 2, "Reaper"),
            ],
            "buildings": [
                (2137, 2, "CommandCenter", 95, 50, 3737, 4912),
                (3150, 2, "CommandCenter", 90, 75, 4750, None),
            ],
        }
        frames = [
            {"units": [(1, False, 45), (2, True, 45), (3, False, 48)], "commands": []}
        ]
        checked.return_value = host, game, frames, {"spawned": 3}
        result = review(Path("first.json"), LIMIT, {}, seed=789)
        self.assertEqual(
            [
                result[key]
                for key in ("scv_deaths", "marine_deaths", "attacker_reaper_deaths")
            ],
            [1, 1, 1],
        )
        self.assertEqual(result["natural_complete_tick"], 3737)
        self.assertFalse(result["natural_intact"])
        self.assertEqual(result["scvs_observed_at_end"], 1)
        self.assertEqual(result["collected_vespene"], 200.0)
        self.assertEqual(result["workers_redirected"], 0)
        self.assertEqual(result["charged_actions"], 42)
        self.assertEqual(result["first_difference_tick"], 2700)
        self.assertEqual(checked.call_args.kwargs["guest_race"], "Terran")
        host["wait_for_support"] = False
        with self.assertRaisesRegex(ValueError, "missing host support policy"):
            review(Path("first.json"), LIMIT, {}, seed=789)

    @patch("builder_raid.run_cases")
    def test_seed_and_host_support_reach_shared_runner(self, runner):
        main(["host", "guest", "out", "--seed", "815", "--review"])
        args, kwargs = runner.call_args
        self.assertIsInstance(args[2], partial)
        self.assertEqual(args[2].keywords, {"seed": 815})
        self.assertEqual(kwargs["seed"], 815)
        self.assertEqual(kwargs["argv"], ["host", "guest", "out", "--review"])
        self.assertEqual(kwargs["limits"], (5000,))
        self.assertTrue(kwargs["host_support"])
        self.assertEqual(kwargs["guest_race"], "Terran")

    @patch("builder_raid.run_cases")
    def test_reinforcements_are_an_explicit_longer_trial(self, runner):
        main(["host", "guest", "out", "--reinforced"])
        args, kwargs = runner.call_args
        self.assertEqual(kwargs["cases"], LONG_CASES)
        self.assertEqual(kwargs["limits"], (REINFORCED,))
        for case in LONG_CASES:
            waves = args[1](case)["waves"]
            self.assertEqual(sum(w["count"] for w in waves), 10)
            self.assertTrue(all(w["tick"] < REINFORCED for w in waves))
        with self.assertRaises(ValueError):
            scenario("late")
