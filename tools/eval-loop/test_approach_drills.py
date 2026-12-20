import unittest
from unittest.mock import patch

from approach_drills import (
    capture,
    cases,
    compare,
    defender_trace,
    first_differences,
    hold_observations,
    matches,
    metrics,
    mixed_contact,
    start_conditions,
    start_differences,
    tracker,
)


class TestApproach(unittest.TestCase):
    def setUp(self):
        self.game = {
            "bases": {"2": ["P", 50, 80], "1": ["Z", 10, 10]},
            "buildings": [
                [50, 2, "Pylon", 30, 70, 70, None],
                [100, 2, "Gateway", 33, 70, 450, None],
                [110, 2, "Pylon", 29, 72, 125, 215],
                [120, 2, "Pylon", 70, 70, 140, None],
            ],
            "born": [[200, 2, "Zealot"], [505, 2, "Zealot"]],
            "positions": [
                [216, 1, "Zergling", 23, 69],
                [220, 2, "Zealot", 31, 72],
                [220, 1, "Zergling", 24, 69],
                [220, 1, "Zergling", 24, 69],
            ],
        }

    def test_crop_translation_and_wall_preserve_attackers_and_target(self):
        sample = tracker(self.game)
        wall = {
            "anchor": [37, 74],
            "guard": [39.5, 73.5],
            "buildings": [["Pylon", 37, 74], ["Gateway", 40.5, 75.5]],
        }
        home = [60.5, 95.5]
        control, _ = next(cases("test", sample, map_home=home))
        alternate, _ = next(cases("test", sample, map_home=home, wall=wall, hold=True))
        self.assertEqual(control["breach_anchor"], [40, 85])
        self.assertEqual(alternate["breach_anchor"], [47, 89])
        self.assertTrue(alternate["breach_hold"])
        self.assertEqual(alternate["p1_units"][-1][2:], [2.5, -0.5])

        def absolute(case):
            x, y = case["breach_anchor"]
            return [
                (x + dx, y + dy)
                for dx, dy in [
                    case["p2_breach"][1:],
                    *[u[2:] for u in case["p2_units"]],
                ]
            ]

        self.assertEqual(absolute(control), absolute(alternate))
        self.assertEqual(absolute(control)[1], (34, 84))
        with self.assertRaises(ValueError):
            next(cases("test", sample, wall=wall))
        for wrong in (
            [],
            [["Pylon", 37, 74], ["Gateway", 37.5, 74.5]],
            [["Pylon", 37, 74], ["Gateway", 40, 75]],
        ):
            with self.assertRaises(ValueError):
                next(
                    cases(
                        "test", sample, map_home=home, wall={**wall, "buildings": wrong}
                    )
                )

    def test_close_ramp_keeps_the_target_four_tiles_from_home(self):
        sample = tracker(self.game)
        sample["home"] = [38.5, 72.5]
        case, _ = next(cases("ramp", sample, map_home=sample["home"]))
        _, dx, dy = case["p2_breach"]
        self.assertAlmostEqual((8.5 - dx) ** 2 + (2.5 - dy) ** 2, 16)
        with self.assertRaises(ValueError):
            sample["home"] = [37.5, 72.5]
            next(cases("near", sample, map_home=sample["home"]))

    def test_fixed_post_requires_observed_hold_and_recomputes_arrivals(self):
        home = [60.5, 95.5]
        case, start = next(cases("test", tracker(self.game), map_home=home, hold=True))
        case["max_loops"] = 8
        evidence = {
            "economy": {
                "workers_start": 8,
                "mining_start": 8,
                "workers_end": 8,
                "elapsed": 8,
                "mined": 0,
            },
            "structures": [[60, 0, 0], [62, 3.5, 0.5]],
            "spawn": {"42": {"x": 41, "y": 87}},
            "attackers": {"100": [-6, -1, 0, -6], "101": [-5.4, -1, 0, -5]},
            "route": [[4, 16, [40 + case["p2_breach"][1], 85 + case["p2_breach"][2]]]],
            "guard_hp": 150,
            "crossings": {"100": 4},
            "remaining": 1,
            "tracks": {
                "100": [[0, -6, -1], [4, 17, 10], [8, 18, 10]],
                "101": [[0, -5.4, -1]],
            },
            "main_arrivals": {"100": 4},
            "hold_steps": 2,
            "guard_track": [[0, 1, 2], [4, 1, 2], [8, 1, 2]],
        }
        row = {
            "raid_orders": evidence,
            "p1_start_xy": start,
            "duel_seed": 1953,
            "arena_cx": 40,
            "arena_cy": 85,
            "end_reason": "economy_window_complete",
        }
        result = metrics(row, case, start)
        self.assertEqual(
            (result["guard_control"], result["first_main"]), ("forced hold", 4)
        )
        for key, value in (
            ("hold_steps", 1),
            ("main_arrivals", {}),
            ("tracks", {}),
            ("guard_track", [[0, 1, 2], [4, 1, 1], [8, 1, 2]]),
        ):
            with self.subTest(key=key), self.assertRaises(ValueError):
                metrics({**row, "raid_orders": {**evidence, key: value}}, case, start)
        with self.assertRaises(ValueError):
            metrics(row, {**case, "breach_hold": False}, start)

    def test_one_tick_and_mirrored_orientation(self):
        sample = tracker(self.game)
        self.assertEqual(
            sample["buildings"],
            [["Pylon", 30, 70, True], ["Gateway", 33.5, 70.5, False]],
        )
        (run, start), (fight, other) = cases("test", sample)
        self.assertEqual(run["p1_units"][-1], ["zealot", 1, 1, -2])
        self.assertEqual(start, other)
        self.assertEqual(run["max_loops"], 284)
        self.assertEqual(run["p2_units"], [["zergling", 1, -6, 1]] * 2)
        self.assertEqual(run["p2_units"], fight["p2_units"])
        self.assertLess(run["p2_breach"][2], 0)
        self.game["positions"].pop()
        with self.assertRaises(ValueError):
            tracker(self.game)

    def test_alternate_post_changes_only_the_starting_guard(self):
        sample = tracker(self.game)
        run, _ = next(cases("test", sample))
        moved, _ = next(cases("test", sample, [-1.5, 1]))
        self.assertEqual(moved["p1_units"].pop(), ["zealot", 1, -1.5, 1])
        run["p1_units"].pop()
        self.assertEqual(run, moved)
        with self.assertRaises(ValueError):
            next(cases("test", sample, [float("nan"), 0]))

    def test_hold_behind_attack_is_distinct_from_active_hold_and_unknown_queue(self):
        track = [[t] for t in range(0, 24, 4)]
        changes = [
            {"elapsed": 0, "command": [23], "queued": []},
            {"elapsed": 4, "command": [23], "queued": [18]},
            {"elapsed": 12, "command": [18], "queued": [18]},
            {"elapsed": 16, "command": [16], "queued": []},
        ]
        self.assertEqual(
            hold_observations(track, changes),
            {"first_loop": 4, "active": 1, "queued": 2, "samples": 6},
        )
        del changes[1]["queued"]
        self.assertIsNone(hold_observations(track, changes))

    def test_first_differences_match_duplicate_types_by_spawn_and_stop_at_death(self):
        def trace(a, b, x, ability):
            orders = [
                {"elapsed": 0, "command": [23, 0, None]},
                {"elapsed": 4, "command": [ability, 0, [x, 5]]},
            ]
            return defender_trace(
                {
                    "defenders": {
                        a: [[0, 74, 0, 0, 160], [4, 74, x, 0, 150], [8, 74, x, 0, 150]],
                        b: [[0, 74, 0, 1, 160]],
                    },
                    "defender_orders": {a: orders, b: orders},
                }
            )

        base = trace("a", "b", 1, 18)
        self.assertEqual(first_differences(base, trace("b", "a", 0.9, 18)), {})
        other = trace("c", "d", 2, 16)
        other[74, 0, 1].append((4, [3, 1], 16, None, 50))
        diff = first_differences(base, other)
        self.assertEqual(
            diff["ability"],
            {"unit": 74, "spawn": [0, 0], "loop": 4, "left": 18, "right": 16},
        )
        self.assertEqual(diff["position_one_tile"]["loop"], 4)
        self.assertEqual(diff["target_one_tile"]["right"], [2, 5])
        self.assertNotIn("hp_shield", diff)

    def test_mixed_defense_uses_local_sightings_once_and_preserves_other_bases(self):
        units = [
            [1, 0, "Nexus", 50.5, 80.5, 0, 0, True],
            [2, 0, "Pylon", 42, 78, 0, 0, True],
            [3, 0, "WarpGate", 39.5, 74.5, 0, 0, True],
            [4, 0, "Stalker", 39, 74, 0, 0, True],
            [5, 0, "Zealot", 41, 74, 0, 0, True],
            [6, 0, "Nexus", 98.5, 24.5, 0, 0, False],
            [7, 0, "Adept", 43, 78, 0, 0, False],
            [8, 1, "Zergling", 36, 75],
            [9, 1, "Zergling", 36, 74],
        ]
        arriving = [[10, 1, "Zergling", 28, 73], [11, 1, "Zergling", 2, 8]]
        frames = [
            {"tick": 200, "units": units},
            {"tick": 248, "units": arriving},
            {"tick": 252, "units": arriving},
            {"tick": 400, "units": []},
        ]
        with self.assertRaisesRegex(ValueError, "missing capture tick"):
            mixed_contact(frames, 208, [42, 78], 120)
        other = [12, 0, "Nexus", 40.5, 80.5, 0, 0, True]
        with self.assertRaisesRegex(ValueError, "starting Nexus"):
            mixed_contact(
                [{"tick": 200, "units": units + [other]}, *frames[1:]],
                200,
                [42, 78],
                200,
            )
        frames.insert(0, {"tick": 0, "units": units[:1]})
        units.append(other)
        sample = mixed_contact(frames, 200, [42, 78], 200)
        self.assertEqual(sample["home"], [50.5, 80.5])
        self.assertEqual(sample["escorts"], [["stalker", 1, -3, -4]])
        self.assertEqual(sample["arrivals"], [[48, -14, -5]])
        run, attack = [c for c, _ in cases("mixed", sample, map_home=[50.5, 80.5])]
        self.assertEqual(attack["p2_breach"][0], "attack")
        self.assertEqual(run["breach_arrivals"], sample["arrivals"])
        self.assertIn(["nexus", 1, 56.5, -53.5], run["p1_units"])
        self.assertEqual(len(run["p2_units"]), 2)
        lead = {**sample, "units": sample["units"][:-1]}
        opening, _ = next(cases("lead", lead, map_home=sample["home"]))
        self.assertEqual(len(opening["p2_units"]), 1)
        self.assertEqual(opening["breach_arrivals"], [[48, -14, -5]])
        for invalid in ({**lead, "arrivals": []}, {**lead, "units": lead["units"][:1]}):
            with self.assertRaisesRegex(ValueError, "no pack"):
                next(cases("alone", invalid, map_home=sample["home"]))
        with self.assertRaises(ValueError):
            mixed_contact(frames, 200, [42, 78], 204)
        with self.assertRaises(ValueError):
            mixed_contact(frames, 200, [44, 78], 200)
        self.assertFalse(matches([[0, 1, 2], [48, 1, 2]], [[0, 1, 2], [52, 1, 2]]))
        self.assertFalse(matches([[74, 1, 2], [73, 1, 2]], [[74, 1, 2], [74, 1, 2]]))

    def test_combat_start_comparison_distinguishes_clock_and_facing(self):
        contact = {
            "defenders": [[73, 1, 2, 150, 4, 0.5, 18, []]],
            "attackers": [[105, -3, 2, 35, 0, 0.2, 0, []]],
        }
        row = {
            "start_loop": 28,
            "duel_seed": 1953,
            "raid_orders": {"contact": contact, "grid_routes": [True]},
        }
        first = start_conditions(None, row)
        self.assertEqual(first["reachable"], 1)
        contact["defenders"][0][5] = 1.5
        other = start_conditions(None, {**row, "start_loop": 24})
        check = start_differences([{"start": first}, {"start": other}])
        self.assertEqual(check["different"], ["loop", "defenders.facing"])
        self.assertEqual(check["unobserved"], ["lobby_seed"])
        row["raid_orders"]["grid_routes"] = []
        with self.assertRaisesRegex(ValueError, "ground route"):
            start_conditions(None, row)

    def test_cannot_credit_a_longer_warmup_to_the_bot(self):
        def review(name, *, setups, traces):
            setups["run"] = ({},)
            start = {"loop": 28 if name == "old" else 76, "reachable": 1}
            return {"build": "same", "cases": {"run": {"start": start}}}

        with patch("approach_drills.review", review):
            with self.assertRaisesRegex(ValueError, "setup clock"):
                compare("old", "new")
            with self.assertRaisesRegex(ValueError, "setup clock"):
                compare("new", "new", ["old"])
            with self.assertRaisesRegex(ValueError, "setup clock"):
                compare("new", "new", [], ["old"])

    def test_closed_wall_cannot_score_a_bot_change(self):
        def review(name, *, setups, traces):
            setups["run"] = ({},)
            return {"build": name, "cases": {"run": {"start": {"reachable": 0}}}}

        with (
            patch("approach_drills.review", review),
            self.assertRaisesRegex(ValueError, "layout control"),
        ):
            compare("base", "trial")

    def test_partial_repeats_show_when_a_regression_reverses(self):
        def review(name, *, setups, traces):
            cases = {
                "run": {
                    "reached_main": {"base": 0, "trial": 13, "base2": 14, "trial2": 0}[
                        name
                    ]
                }
            }
            if not name.endswith("2"):
                cases["other"] = {"reached_main": 1}
            for k in cases:
                setups[k] = ({"id": k},)
            return {"build": name.rstrip("2"), "cases": cases}

        with patch("approach_drills.review", review):
            pairs = compare("base", "trial", ["base2"], ["trial2"])["cases"]
            self.assertEqual(pairs["run"]["baseline_arrivals"], [0, 14])
            self.assertEqual(pairs["run"]["candidate_arrivals"], [13, 0])
            self.assertTrue(pairs["run"]["arrival_ranges_overlap"])
            self.assertNotIn("candidate_arrivals", pairs["other"])
            with self.assertRaisesRegex(ValueError, "candidate build"):
                compare("base", "trial", [], ["base2"])

    def test_repeat_reports_noise_and_checks_the_reference(self):
        def review(name, *, setups, traces):
            setups["run"] = ({"id": "run"}, name == "shifted")
            score = {
                "initial_defense": [
                    [73, 0, 1, 150, 23 if name == "repeat" else 0, None]
                ],
                "reached_main": 5 if name == "repeat" else 0,
            }
            return {
                "build": "new" if name == "trial" else "base",
                "cases": {"run": score},
            }

        with patch("approach_drills.review", review):
            pair = compare("base", "trial", ["repeat"])["cases"]["run"]
            self.assertEqual(pair["baseline_arrivals"], [0, 5])
            self.assertFalse(pair["same_initial_defense"])
            with self.assertRaisesRegex(ValueError, "baseline build"):
                compare("base", "trial", ["trial"])
            with self.assertRaisesRegex(ValueError, "identical starts"):
                compare("base", "trial", ["shifted"])
            with self.assertRaisesRegex(ValueError, "changed setup"):
                compare("base", "shifted")

    def test_capture_waits_for_a_different_guard(self):
        guard = [3, 0, "Zealot", 31, 72]
        units = [
            [1, 0, "Nexus", 50, 80],
            [2, 0, "Pylon", 30, 70, 1, 0, True],
            guard,
            [4, 1, "Zergling", 24, 69],
            [5, 1, "Zergling", 23, 69],
            [6, 1, "Zergling", 5, 12],
        ]
        frames = [
            {"tick": 220, "units": units},
            {"tick": 240, "units": [guard]},
            {"tick": 500, "units": [[7, 0, "Zealot", 31, 72]]},
        ]
        with self.assertRaisesRegex(ValueError, "missing next Zealot"):
            capture(frames[:2], 220)
        sample = capture(frames, 220)
        self.assertEqual(sample["relief"], 500)
        self.assertEqual(len(sample["units"]), 3)

    def test_reject_moved_wall_wrong_side_missing_frames_and_bad_pack(self):
        case, start = next(cases("test", tracker(self.game)))
        evidence = {
            "economy": {
                "workers_start": 8,
                "mining_start": 8,
                "workers_end": 9,
                "elapsed": 284,
                "mined": 45,
            },
            "structures": [[60, 0, 0], [62, 3.5, -0.5]],
            "spawn": {"42": {"x": 81, "y": 86}},
            "attackers": {"100": [-6, 1, 0, -6], "101": [-5.4, 1, 0, -5]},
            "route": [[4, 16, [80 + case["p2_breach"][1], 88 + case["p2_breach"][2]]]],
            "guard_hp": 30,
            "crossings": {"100": 52},
            "remaining": 0,
        }
        row = {
            "raid_orders": evidence,
            "p1_start_xy": start,
            "duel_seed": 1953,
            "arena_cx": 80,
            "arena_cy": 88,
            "end_reason": "economy_window_complete",
        }
        self.assertTrue(case["breach_mining"])
        evidence["economy"]["mining_start"] = 7
        with self.assertRaisesRegex(ValueError, "mining warmup"):
            metrics(row, case, start)
        evidence["economy"]["mining_start"] = 8
        score = metrics(row, case, start)
        self.assertEqual((score["crossed"], score["remaining"]), (1, 0))
        with self.assertRaises(ValueError):
            metrics(row, case, [0, 0])
        for key, value in (
            ("missing", [12]),
            ("structures", [[60, 0, 1], [62, 3.5, -0.5]]),
            ("route", [[4, 23, 42]]),
            ("attackers", {"100": [-6, 1, 0, -6], "101": [-8, 1, 0, -7]}),
        ):
            with self.subTest(key=key), self.assertRaises(ValueError):
                metrics({**row, "raid_orders": {**evidence, key: value}}, case, start)


if __name__ == "__main__":
    unittest.main()
