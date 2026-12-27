import unittest

from air_cover import (
    CASES,
    LIMITS,
    check_advances,
    combat_metrics,
    final_economy,
    scenario,
)


class AirCoverTest(unittest.TestCase):
    def test_early_victory_does_not_use_stale_worker_counts(self):
        host = {
            "result": "Victory",
            "end_tick": 7848,
            "checkpoints": [{"tick": 7616, "workers": 23, "bases": [{"assigned": 17}]}],
            "score": {"collected_minerals": 4015, "collected_vespene": 20},
        }
        self.assertIsNone(final_economy(host)["surviving_workers"])
        self.assertIsNone(final_economy(host)["assigned_at_halls"])
        host["result"] = "Limit"
        with self.assertRaisesRegex(ValueError, "checkpoint"):
            final_economy(host)
        host["end_tick"] = 7616
        self.assertEqual(final_economy(host)["assigned_at_halls"], 17)

    def test_replay_case_retains_exact_waves_and_targets(self):
        south = scenario("south")
        self.assertEqual(south["home"], [124.5, 159.5])
        self.assertEqual(south["natural"], [124.5, 160.5])
        self.assertEqual(south["advance_points"], [[123.5, 52.5]])
        self.assertEqual(
            [
                (w["tick"], w["kind"], w["count"], w["dx"], w["dy"])
                for w in south["front"]
            ],
            [
                (3028, 73, 4, -1, -107),
                (3684, 73, 2, -2.5, -105.5),
                (4856, 80, 1, -0.86, -14.57),
                (5612, 80, 1, 5.74, -12.83),
            ],
        )
        for name in CASES:
            mobile = [w for w in scenario(name)["front"] if w["kind"] != 67]
            self.assertEqual(mobile[:2], south["front"][:2])
        self.assertEqual(
            scenario("scouted_quiet")["front"], scenario("scouted")["front"][:3]
        )
        self.assertEqual(scenario("single")["front"], south["front"][:-1])
        self.assertEqual(scenario("east")["front"][2]["dx"], 14.57)
        self.assertEqual(scenario("late")["front"][-1]["tick"], 6188)
        self.assertEqual(LIMITS, (6720, 7680, 8064))

    def test_advance_checks_tick_destination_and_actor(self):
        spec = scenario("single")
        away = spec["advance_points"][0]
        home = spec["natural"]
        orders = (
            [[3032, tag, away] for tag in range(1, 5)]
            + [[3688, tag, away] for tag in (5, 6)]
            + [[4860, 7, home]]
        )
        self.assertEqual(check_advances({"advance_targets": orders}, spec)[7], 80)
        for bad in (
            orders[:-1],
            orders[:-1] + [[4864, 7, home]],
            orders[:-1] + [[4860, 7, away]],
            orders[:-1] + [[4860, 6, home]],
            orders[:-2] + [[3032, 6, away], orders[-1]],
        ):
            with self.assertRaisesRegex(ValueError, "advance"):
                check_advances({"advance_targets": bad}, spec)

    def test_observed_shots_and_named_queen_target(self):
        def unit(tag, enemy, kind, cooldown=0, target=None):
            return [tag, enemy, kind, 123, 155, 175, cooldown, target]

        def sample(tick, units, *commands):
            return {"tick": tick, "units": units, "commands": commands}

        ray = unit(3, True, 80)
        spore = {"code": 1, "ability": 1167, "point": [127, 156]}
        rejected = {**spore, "code": 2}
        samples = [
            sample(4856, [unit(1, False, 99), unit(2, False, 126)], spore, rejected),
            sample(4860, [ray, unit(1, False, 99), unit(2, False, 126, 0, 3)]),
            sample(4864, [ray, unit(1, False, 99, 10, 3), unit(2, False, 126, 8, 3)]),
            sample(4868, [ray, unit(1, False, 99, 6, 3), unit(2, False, 126, 4, 3)]),
        ]
        stats = combat_metrics(samples, {3: 80})
        self.assertEqual(stats["first_pressure_seen"], 4860)
        self.assertEqual(stats["spore_commands"], [{"tick": 4856, "point": [127, 156]}])
        self.assertEqual(stats["first_spore_fire"]["tick"], 4864)
        self.assertEqual(stats["queen_engagements"][2]["first_target"]["tick"], 4860)
        self.assertEqual(stats["queen_engagements"][2]["first_shot"]["tick"], 4864)
        with self.assertRaisesRegex(ValueError, "wrong kind"):
            combat_metrics(samples, {3: 55})


if __name__ == "__main__":
    unittest.main()
