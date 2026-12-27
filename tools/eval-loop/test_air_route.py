import unittest

from air_route import (
    AIR,
    AIR_TICK,
    BEHIND,
    COHORT_TICK,
    ROACHES,
    STARPORTS,
    measure,
    scenario,
)


def air_waves(case):
    return [w for w in scenario(case)["front"] if w["kind"] == 55]


def unit(tag, kind, point, hp, enemy=False):
    return (tag, enemy, kind, *point, hp, 0, None)


class AirRouteTest(unittest.TestCase):
    def test_early_finish_cannot_hide_missing_reinforcements(self):
        with self.assertRaisesRegex(ValueError, "before the reinforcement wave"):
            measure([], [], 1)

    def test_only_banshees_vary(self):
        ground = scenario("ground")["front"]
        for case in ("route", "behind", "early", "late", "left", "right", "single"):
            self.assertEqual(
                [w for w in scenario(case)["front"] if w["kind"] != 55], ground
            )
        self.assertEqual(len(air_waves("single")), 1)
        for case, expected_tick, positions in (
            ("route", AIR_TICK, AIR),
            ("behind", AIR_TICK, BEHIND),
            ("early", AIR_TICK - 64, AIR),
            ("late", AIR_TICK + 64, AIR),
            ("left", AIR_TICK, [(x + 2.8, y + 1.1) for x, y in AIR]),
            ("right", AIR_TICK, [(x - 2.8, y - 1.1) for x, y in AIR]),
        ):
            self.assertEqual(
                [(w["tick"] + 4, w["dx"], w["dy"]) for w in air_waves(case)],
                [
                    (expected_tick, round(x - 32.5, 2), round(y - 139.5, 2))
                    for x, y in positions
                ],
            )

    def test_tracks_injected_and_other_roaches_and_both_starports(self):
        initial = [unit(i, 110, p, 145) for i, p in enumerate(ROACHES, 1)]
        earlier = unit(99, 110, ROACHES[-1], 145)
        point = (113, 23)
        attack = {
            "source": 2,
            "ability": 23,
            "code": 1,
            "point": point,
            "target": None,
            "tags": [1],
        }
        samples = [None] * (COHORT_TICK // 4 - 1) + [
            {"tick": COHORT_TICK - 4, "units": [earlier], "commands": []},
            {"tick": COHORT_TICK, "units": [*initial, earlier], "commands": [attack]},
            {
                "tick": COHORT_TICK + 4,
                "units": [
                    unit(1, 110, point, 123),
                    unit(99, 110, point, 145),
                    unit(20, 55, point, 140, True),
                    unit(21, 28, STARPORTS[0], 1200, True),
                ],
                "commands": [],
            },
        ]
        losses = [[COHORT_TICK + 4, 2, "Starport", 118, 34, "Roach", False]]
        result = measure(samples, losses, 1)
        self.assertEqual(result["injected"], {"spawned": 5, "reached": 1, "alive": 1})
        self.assertEqual(result["other"], {"reached": 1, "alive": 1})
        self.assertEqual(result["first_outbound_attack"], COHORT_TICK)
        self.assertEqual(result["first_injected_damage"], COHORT_TICK + 4)
        self.assertEqual(result["first_banshee_seen"], COHORT_TICK + 4)
        self.assertEqual(
            [s["maximum_hp_loss"] for s in result["starports"]], [100, 1300]
        )
        self.assertIsNone(measure(samples, [], 1)["starports"][1]["minimum_hp"])

    def test_rejects_missing_injected_cohort(self):
        empty = {"units": []}
        with self.assertRaisesRegex(ValueError, "verify each injected Roach"):
            measure([empty] * (COHORT_TICK // 4 + 1), [], 1)
