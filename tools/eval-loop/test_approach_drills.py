import unittest

from approach_drills import capture, cases, metrics, tracker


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
            "economy": {"workers_start": 8, "workers_end": 8, "elapsed": 8, "mined": 0},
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
