import unittest

from static_contact import production, scenario, score


class StaticContactTest(unittest.TestCase):
    def test_controls_keep_terrain_and_initial_column(self):
        base = scenario("spine")["front"]
        self.assertEqual(
            scenario("plain")["front"], [w for w in base if w["kind"] != 98]
        )
        self.assertEqual(scenario("relief")["front"][: len(base)], base)
        for case, tick in (("relief", 824), ("strong", 500)):
            extra = scenario(case)["front"][len(base) :]
            self.assertEqual(len(extra), 6)
            self.assertTrue(all(w["tick"] == tick and w["ally"] for w in extra))

    def test_opening_builds_all_marines(self):
        spec = production("spine")
        self.assertFalse(any(w["ally"] for w in spec["front"]))
        self.assertEqual(
            [(w["kind"], w["tick"]) for w in spec["front"]],
            [(137, 3004), (98, 4328), (110, 4500)],
        )
        frame = {
            "tick": 4800,
            "units": [[1, False, 48, 77, 54, 45], [2, True, 98, 72, 50, 300]],
        }
        game = {"born": [[3700, 2, "Marine"]], "kills": []}
        self.assertEqual(
            score("spine", 2, game, [frame], opening=True)["marine_hp"], 45
        )

    def test_requires_contact_and_complete_accounting(self):
        marines = [[i, False, 48, 77, 54, 45] for i in range(1, 6)]
        gun = [11, True, 98, 72, 50, 300]

        def check(enemy, kills):
            return score(
                "spine", 2, {"kills": kills}, [{"tick": 608, "units": marines + enemy}]
            )

        with self.assertRaises(ValueError):
            check([gun], [])
        losses = [[605, 2, "Marine"], [607, 1, "Roach"]]
        for enemies in (
            [],
            [[11, True, 98, 72, 50, 230]],
            [[11, True, 98, 42, 50, 300]],
        ):
            with self.assertRaises(ValueError):
                check(enemies, losses)
        r = check([gun], losses)
        self.assertEqual(
            (r["marines_lost"], r["roaches_killed"], r["marine_hp"]), (1, 1, 225)
        )
