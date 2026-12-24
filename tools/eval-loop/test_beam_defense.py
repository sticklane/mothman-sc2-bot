import unittest

from beam_defense import CASES, scenario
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
