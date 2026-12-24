import unittest

from reinforcement_drill import CASES, TYPES, casualties, check_spawns, scenario


class ReinforcementTest(unittest.TestCase):
    def test_all_fronts_have_distinct_live_schedules(self):
        for front, cases in CASES.items():
            schedules = set()
            for name in cases:
                waves = scenario(front, name)["front"]
                self.assertTrue(
                    all(w["tick"] % 4 == 0 and w["tick"] < 6720 for w in waves)
                )
                schedules.add(tuple((w["tick"], w["kind"], w["count"]) for w in waves))
            self.assertEqual(len(schedules), len(cases))

    def test_separate_hall_and_ignore_starting_base(self):
        spec = scenario("creep", "open")
        game = {
            "buildings": [(0, 2, "Hatchery"), (3402, 2, "Hatchery")],
            "born": [(4402, 2, "Queen"), (4402, 1, "Marine")],
        }
        self.assertEqual(check_spawns(spec, game, 1, {}), 0)
        game["buildings"].pop()
        with self.assertRaisesRegex(ValueError, "missing"):
            check_spawns(spec, game, 1, {})

    def test_battery_must_be_powered_and_on_time(self):
        spec = scenario("battery", "thin")
        game = {
            "buildings": [],
            "born": [(w["tick"] + 2, 2, TYPES[w["kind"]]) for w in spec["front"]],
        }
        battery = {"powered_frames": 0, "energy_spent": 55}
        evidence = {"batteries": {"a": battery}}
        with self.assertRaisesRegex(ValueError, "powered"):
            check_spawns(spec, game, 1, evidence)
        battery["powered_frames"] = 1
        self.assertEqual(check_spawns(spec, game, 1, evidence), 55)
        game["born"][1] = (4045, 2, "ShieldBattery")
        with self.assertRaisesRegex(ValueError, "mistimed"):
            check_spawns(spec, game, 1, evidence)

    def test_pre_loss_count_is_local_and_uses_previous_observation(self):
        game = {
            "kills": [
                (8, 1, "Reaper", 10, 10, "Stalker"),
                (9, 2, "Marine", 10, 10, "Reaper"),
            ]
        }
        frame = {
            "omissions": [],
            "units": [
                [1, False, 49, 10, 10, 1],
                [2, False, 48, 18, 10, 45],
                [3, False, 48, 19, 10, 45],
                [4, True, 48, 11, 10, 45],
                [5, False, 45, 11, 10, 45],
            ],
        }
        rows = list(casualties(game, 1, [None, frame, None]))
        self.assertEqual([(r["nearby"], r["total"]) for r in rows], [(2, 3)])
        frame["omissions"] = [1]
        with self.assertRaisesRegex(ValueError, "incomplete"):
            list(casualties(game, 1, [None, frame, None]))
