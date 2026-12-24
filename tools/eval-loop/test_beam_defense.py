import unittest

from beam_defense import CASES, scenario, support_outcome
from native_duel import validate_front_evidence


class BeamDefense(unittest.TestCase):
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
