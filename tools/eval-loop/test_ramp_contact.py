import unittest

from ramp_contact import scenario, score


class RampContactTest(unittest.TestCase):
    def test_controls_only_remove_the_selected_buildings(self):
        site = scenario("site")
        for name, removed in (("pylons", {1910}), ("open", {1910, 60})):
            self.assertEqual(
                scenario(name)["front"],
                [w for w in site["front"] if w["kind"] not in removed],
            )
        mass = scenario("mass")["front"]
        delay = scenario("delay")["front"]
        self.assertEqual(mass[:-6], site["front"])
        self.assertEqual(delay[:-6], site["front"])
        self.assertEqual(delay[-6:], [dict(w, tick=440) for w in mass[-6:]])
        self.assertEqual(
            scenario("site", opening=True)["front"],
            [dict(w, tick=w["tick"] + 4000) for w in site["front"] if not w["ally"]],
        )
        with self.assertRaises(ValueError):
            scenario("delay", opening=True)

    def test_counts_the_return_and_checks_power(self):
        enemies = [[20, True, 74, 113, 29, 160]]
        marines = [[i, False, 48, 90, 28, 45] for i in range(4)]
        game = {"kills": [[300, 1, "Marine"], [480, 1, "Marine"], [500, 2, "Stalker"]]}
        samples = [{"tick": 256, "units": enemies}, {"tick": 2016, "units": marines}]
        batteries = {
            str(i): {"powered_frames": 4, "energy_spent": 2.0} for i in range(3)
        }

        def check():
            return score(scenario("site"), 1, game, samples, {"batteries": batteries})

        r = check()
        self.assertEqual(
            (r["first_10s_lost"], r["marines_lost"], r["marine_hp"]), (1, 2, 180)
        )
        self.assertEqual(r["defenders_lost"]["Stalker"], 1)
        self.assertEqual(r["battery_energy_drop"], 6)
        for field, bad in (("powered_frames", 0), ("energy_spent", float("nan"))):
            with self.subTest(field=field):
                previous = batteries["1"][field]
                batteries["1"][field] = bad
                with self.assertRaises(ValueError):
                    check()
                batteries["1"][field] = previous
        enemies[0][3] = 50
        with self.assertRaises(ValueError):
            check()
        enemies[0][3] = 113
        marines.pop()
        with self.assertRaises(ValueError):
            check()
