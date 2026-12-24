import unittest

from beam_defense import (
    CASES,
    beam_state,
    reload_steps,
    scenario,
    support_groups,
    support_outcome,
    worker_recovery,
)
from native_duel import validate_front_evidence


class BeamDefense(unittest.TestCase):
    def test_recovery_counts_only_final_continuous_stop_after_accepted_move(self):
        move = {"tags": [1, 2, 3, 4], "ability": 16, "code": 1}

        def frame(tick, *commands):
            units = [
                [1, False, 84, 9, 12, 40, 0, None],
                [2, False, 84, 9, 12, 40, 0, 123],
                [4, False, 84, 9, tick, 40, 0, None],
            ]
            return {"tick": tick, "commands": commands, "units": units}

        samples = [
            frame(168, move),
            frame(172),
            frame(180),
            frame(184, move | {"code": 2}),
            frame(188),
        ]
        rows = worker_recovery(samples, {1, 2, 3, 4}, (0, 0))
        self.assertEqual([r["tag"] for r in rows], [1, 2, 4])
        self.assertEqual([r["stationary_untargeted_loops"] for r in rows], [8, 0, 0])
        self.assertEqual(rows[0]["distance_home"], 15)
        self.assertEqual(rows[0]["last_move"], 168)
        self.assertEqual(worker_recovery(samples, {5}, (0, 0)), [])

    def test_geometry_and_support_vary_independently(self):
        for case in CASES:
            with self.subTest(case=case):
                central = scenario(case, False)
                flank = scenario(case, True)
                self.assertEqual(central["front"][:-1], flank["front"][:-1])
                self.assertNotEqual(central["front"][-1], flank["front"][-1])
                for spec in (central, flank):
                    self.assertEqual(spec["natural"], [34, 149])
                    self.assertTrue(spec["advance"])
                    self.assertEqual(
                        [
                            (w["kind"], w["count"])
                            for w in spec["front"]
                            if not w["ally"]
                        ],
                        [(495, 1)],
                    )
        self.assertEqual(scenario("forward", False)["front"][0]["kind"], 74)
        self.assertEqual(len(scenario("drones", False)["front"]), 1)

    def test_change_squad_size_without_changing_the_raid(self):
        for flank in (False, True):
            for case, size in (("trio", 3), ("patrol", 4), ("reinforced", 5)):
                spec = scenario(case, flank)
                self.assertEqual(spec["front"][0]["count"], size)
                spec["front"][0]["count"] = 4
                self.assertEqual(spec, scenario("patrol", flank))

    def test_mixed_squad_requires_each_spawn_and_the_same_tags_at_contact(self):
        frames = [{"units": []} for _ in range(41)]
        original = [[1, False, 48], [2, False, 48], [3, False, 48], [4, False, 692]]
        frames[25]["units"] = [[7, False, 48]]
        frames[26]["units"] = original + [[7, False, 48], [8, True, 692]]
        frames[40]["units"] = original + [[9, False, 692]]
        self.assertEqual(support_groups(frames, "cyclone"), {48: {1, 2, 3}, 692: {4}})
        frames[40]["units"] = original[:3] + [[9, False, 692]]
        with self.assertRaises(ValueError):
            support_groups(frames, "cyclone")
        frames[40]["units"] = original
        frames[26]["units"] = original[:3] + [[4, False, 48]]
        with self.assertRaises(ValueError):
            support_groups(frames, "cyclone")
        frames[26]["units"] = original + [[5, False, 692]]
        with self.assertRaises(ValueError):
            support_groups(frames, "cyclone")

    def test_follow_original_squad_across_simultaneous_orders(self):
        sent = {"tags": [1, 2, 9], "point": [1, 5], "ability": 23, "code": 1}
        frames = [
            {
                "tick": 168,
                "units": [],
                "commands": [
                    sent,
                    sent | {"code": 2, "tags": [3]},
                    sent | {"point": [1, 98], "tags": [4]},
                ],
            },
            {
                "tick": 172,
                "units": [
                    [1, False, 74, 1, 4, 160, 10, None],
                    [3, False, 74, 1, 55, 160, 0, None],
                    [9, False, 74, 1, 66, 160, 0, None],
                ],
                "commands": [sent],
            },
            {
                "tick": 300,
                "units": [
                    [1, False, 74, 1, 65, 140, 0, None],
                ],
                "commands": [],
            },
        ]
        result = support_outcome(frames, {1, 2, 3, 4}, (1, 1), (1, 99))
        self.assertEqual(result["home_attack_orders"], [[168, 2], [172, 2]])
        self.assertEqual(result["sent_home"], 2)
        self.assertEqual(result["first_home_cooldown"], 172)
        self.assertEqual(result["first_crossing"], 172)
        self.assertEqual(result["crossed_midfield"], 2)
        self.assertEqual(result["crossed_without_home_order"], 1)

    def test_reload_displacement_stops_at_next_shot_or_lost_vision(self):
        move = {"code": 1, "tags": [1, 2], "ability": 16, "point": [3, 0]}

        def frame(tick, x, cooldown, visible, *commands):
            units = [[1, False, 48, x, 0, 23, cooldown, None]]
            if visible:
                units.append([5, True, 495, -4, 0, 160, 0, None])
            return {"tick": tick, "units": units, "commands": commands}

        events = reload_steps(
            [
                frame(100, 0, 0, True, move),
                frame(104, 0, 10, True, move),
                frame(108, 0.25, 6, True, move | {"code": 2}),
                frame(112, 0.5, 2, True),
                frame(116, 0.5, 12, True),
                frame(120, 1, 8, True, move),
                frame(124, 2, 4, False),
                frame(128, 3, 11, True),
            ],
            {1},
            5,
        )
        self.assertEqual(len(events), 2)
        self.assertEqual(events[0]["requested"], 3)
        self.assertEqual(events[0]["distance_moved"], 0.5)
        self.assertEqual(events[0]["next_cooldown_rise"], 116)
        self.assertEqual(events[0]["range_after"], 4.5)
        self.assertIsNone(events[1]["next_cooldown_rise"])
        self.assertIsNone(events[1]["distance_moved"])

    def test_beam_energy_does_not_bridge_visibility_gaps_or_different_tags(self):
        observed = [
            {"tick": 168, "oracles": [[4, True, 12.5]]},
            {"tick": 172, "oracles": [[4, True, 12.0], [5, True, 6.0]]},
            {"tick": 176, "oracles": [[5, False, 0.0]]},
            {"tick": 180, "oracles": [[4, True, 1.0]]},
            {"tick": 184, "oracles": [[4, False, 0.0]]},
        ]
        result = beam_state(observed, 4)
        self.assertEqual(result["intervals"], 1)
        self.assertEqual(result["energy_per_four_loops"], [0.5, 0.5])
        self.assertEqual(result["last_active"], [180, 1.0])
        self.assertEqual(result["observed_off"], [184])
        self.assertIsNone(beam_state([{"tick": 180}], 4))

    def test_worker_raid_requires_accepted_orders_from_the_active_oracle(self):
        spec = scenario("home", False, True)
        evidence = {
            "spawned": 1,
            "observed": 1,
            "front_spawned": 2,
            "issued": 2,
            "focus": True,
            "burrowed_frames": 0,
            "beam_confirmed": {"4": 168},
            "worker_targets": [[172, 4, 5]],
        }

        def check(e):
            validate_front_evidence(e, spec["front"], advance=True, focus=True)

        check(evidence)
        for change in (
            {"issued": 1},
            {"worker_targets": []},
            {"worker_targets": [[172, 3, 5]]},
            {"worker_targets": [[168, 4, 5]]},
            {"worker_targets": [[173, 4, 5]]},
        ):
            with self.subTest(change=change), self.assertRaises(ValueError):
                check(evidence | change)
        with self.assertRaises(ValueError):
            validate_front_evidence(evidence, spec["front"], advance=True)

    def test_toggle_without_observed_buff_cannot_pass(self):
        front = scenario("forward", False)["front"]
        evidence = {
            "spawned": 1,
            "observed": 1,
            "front_spawned": 2,
            "issued": 1,
            "focus": False,
            "burrowed_frames": 0,
            "beam_confirmed": {"4": 168},
        }
        validate_front_evidence(evidence, front, advance=True)
        for invalid in (
            None,
            {},
            {"0": 168},
            {"4": 167},
            {"4": True},
            {"4": 168, "5": 168},
            {"04": 168},
            {"x": 168},
        ):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                validate_front_evidence(
                    evidence | {"beam_confirmed": invalid}, front, advance=True
                )
        with self.assertRaises(ValueError):
            validate_front_evidence(evidence, front)
        with self.assertRaises(ValueError):
            validate_front_evidence(evidence | {"issued": 0}, front, advance=True)
