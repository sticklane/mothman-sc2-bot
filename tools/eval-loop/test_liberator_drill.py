import unittest

from liberator_drill import scenario, tank_metrics


class ZoneDrill(unittest.TestCase):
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
