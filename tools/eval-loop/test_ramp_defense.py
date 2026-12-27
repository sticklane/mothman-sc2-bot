import unittest
from collections import Counter

from ramp_defense import MARINE, PROBE, STARTS, ZEALOT, participation, scenario


class RampDefense(unittest.TestCase):
    def test_recorded_attacks(self):
        for site, counts in (
            ("north", (5, 16)),
            ("south", (4, 14)),
            ("pylon", (5, 14)),
        ):
            start = STARTS[site]
            normal = scenario(start, "advance")
            self.assertNotIn("worker_focus", normal)
            for focus in ("worker", "combat"):
                self.assertEqual(
                    scenario(start, focus), dict(normal, worker_focus=focus)
                )
            front = normal["front"]
            self.assertEqual(
                Counter(row["kind"] for row in front),
                {ZEALOT: counts[0], PROBE: counts[1]},
            )
            x, y = start["home"]
            for wave, (tick, kind, px, py) in zip(
                front, start["arrivals"], strict=True
            ):
                self.assertEqual(wave["kind"], kind)
                self.assertEqual(wave["tick"] % 4, 0)
                self.assertIn(wave["tick"] + 4 - tick, range(4))
                self.assertAlmostEqual(x + wave["dx"], px)
                self.assertAlmostEqual(y + wave["dy"], py)
            for case, delta in (("early", -128), ("late", 128)):
                self.assertEqual(
                    scenario(start, case)["front"],
                    [dict(wave, tick=wave["tick"] + delta) for wave in front],
                )
            for case, kind in (("zealots", ZEALOT), ("probes", PROBE)):
                self.assertEqual(
                    scenario(start, case)["front"],
                    [wave for wave in front if wave["kind"] == kind],
                )
            self.assertEqual(
                scenario(start, "scout")["front"],
                scenario(start, "probes")["front"][:1],
            )
        with self.assertRaises(ValueError):
            scenario(STARTS["north"], "unknown")

    def test_only_accepted_orders_and_distinct_shooters_before_loss(self):
        def frame(tick, cooldowns, *orders):
            units = [
                [tag, False, MARINE, 1, 2, 45, cooldown, None]
                for tag, cooldown in enumerate(cooldowns, 1)
            ]
            units.extend(
                [
                    [4, True, PROBE, 1, 1, 40, 0, None],
                    [5, True, ZEALOT, 1, 1, 150, 0, None],
                ]
            )
            return {"tick": tick, "units": units, "commands": orders}

        aim = {"code": 1, "ability": 23, "target": 4, "tags": [1, 2, 3]}
        frames = [
            frame(4, [0, 0], aim),
            frame(8, [10, 0], dict(aim, code=2), dict(aim, target=[1, 2])),
            frame(12, [0, 0], aim, dict(aim, ability=16, target=5)),
            frame(16, [10, 0], dict(aim, tags=[2])),
            frame(20, [0, 10], dict(aim, target=5, ability=3674)),
        ]
        data = participation(frames, 8, 20)
        self.assertEqual(data["marines_firing"], 1)
        self.assertEqual(data["first_target"], {"Probe": 12})
        self.assertEqual(data["ordered_recipients"], {"Probe": 3})
        data = participation(frames, 8, None)
        self.assertEqual(data["marines_firing"], 2)
        self.assertEqual(data["first_target"]["Zealot"], 20)
