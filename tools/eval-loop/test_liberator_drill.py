import unittest

from liberator_drill import scenario, sighting_metrics, tank_metrics


class ZoneDrill(unittest.TestCase):
    def test_reinforcement_keeps_the_same_zone_and_precedes_release(self):
        case = scenario("minerals-reinforced")
        self.assertEqual(case["zone"], scenario("minerals")["zone"])
        (wave,) = case["waves"]
        self.assertLess(wave["tick"], case["zone"]["release"])
        self.assertFalse(wave["ally"])
        self.assertGreater(wave["dx"], 90)

    def test_different_mineral_line_angles_keep_the_same_distant_push(self):
        targets = set()
        for case in ("minerals", "minerals-north", "minerals-west"):
            zone = scenario(case)["zone"]
            self.assertEqual(zone["tanks"], scenario("first")["zone"]["tanks"])
            x, y = zone["target"]
            self.assertLess((x - 33.5) ** 2 + (y - 138.5) ** 2, 7**2)
            targets.add((x, y))
        self.assertEqual(len(targets), 3)

    def test_effect_owner_footprint_and_tag_continuity(self):
        zone = scenario("path")["zone"]
        tanks = [[tag, False, 33, 104, 40, 175] for tag in (1, 2, 3)]
        active = [9, 4, 115, 58, 5]
        stop = {"tags": [1, 2], "ability": 4, "code": 1}
        attack = {"tags": [2, 3], "ability": 23, "code": 1, "point": [140, 40]}
        samples = [
            {"tick": 44, "units": tanks, "commands": []},
            {"tick": 112, "units": tanks, "commands": [stop], "zones": [active]},
            {"tick": 464, "units": tanks[1:], "commands": []},
            {
                "tick": 468,
                "units": tanks[1:] + [[4, False, 33, 100, 50, 175]],
                "commands": [attack],
            },
        ]
        result = tank_metrics(samples, zone)
        self.assertEqual(result["hp_at_release"], 350)
        self.assertEqual(result["final_hp"], 350)
        self.assertEqual(result["stopped"], 2)
        self.assertEqual(result["resumed_after_release"], 1)
        for wrong in ([8, 4, 115, 58, 5], [9, 1, 115, 58, 5], [9, 4, 120, 58, 5]):
            samples[1]["zones"] = [wrong]
            with self.assertRaisesRegex(ValueError, "active enemy"):
                tank_metrics(samples, zone)
        samples[0]["units"] = tanks[:2]
        with self.assertRaisesRegex(ValueError, "starting Tanks"):
            tank_metrics(samples, zone)

    def test_setup_varies_defenders_and_orbital_independently(self):
        self.assertEqual(scenario("path")["zone"]["sentries"], 3)
        zone = scenario("inner", sentries=0, orbital=True)["zone"]
        self.assertEqual(zone["sentries"], 0)
        self.assertTrue(zone["orbital"])
        for bad in (
            {"sentries": 4},
            {"sentries": -1},
            {"sentries": True},
            {"orbital": 1},
            {"release": 100},
            {"release": 405},
        ):
            with self.assertRaises(ValueError):
                scenario("close", **bad)

    def test_raw_contact_can_precede_vision_even_with_an_accepted_scan(self):
        def sample(tick, visibility, code):
            return {
                "tick": tick,
                "units": [[1, False, 32], [2, True, 32]],
                "enemy_cells": [[1, 2], [2, visibility]],
                "commands": [{"ability": 399, "code": code}],
            }

        frames = [sample(40, 1, 2), sample(44, 0, 1), sample(48, 2, 2)]
        self.assertEqual(
            sighting_metrics(frames),
            {
                "first_artillery_contact": 40,
                "first_artillery_in_vision": 48,
                "accepted_scans": [44],
            },
        )
        frames[2].pop("enemy_cells")
        self.assertIsNone(sighting_metrics(frames)["first_artillery_in_vision"])
