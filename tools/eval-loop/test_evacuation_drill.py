import unittest

from evacuation_drill import NORTH, SOUTH, line, scenario
from line_pressure import scenario as pressure


class EvacuationTests(unittest.TestCase):
    def test_terran_raids_keep_the_mining_setup_fixed(self):
        def lineup(key, ally):
            return [w for w in pressure(key)["front"] if w["ally"] == ally]

        self.assertEqual(lineup("air", True), lineup("two", True))
        self.assertEqual(lineup("air", False), lineup("guard", False))
        attackers = lineup("two", False)
        self.assertEqual(
            [(w["tick"], w["kind"]) for w in attackers],
            [(300, 55), (300, 105), (300, 110)],
        )
        self.assertLess(attackers[1]["dy"], attackers[0]["dy"])

    def test_terran_returns_follow_original_scvs_only(self):
        def sample(*units):
            return {"tick": 300, "units": units, "commands": []}

        original = [[tag, False, 45, *NORTH, 45, 0, 41] for tag in range(1, 17)]
        samples = [sample() for _ in range(76)]
        samples[4] = samples[75] = sample(
            [41, False, 18, *NORTH, 1500, 0, None], *original
        )
        samples.append(
            sample(
                [42, False, 18, *SOUTH, 1500, 0, None],
                [1, False, 45, *SOUTH, 45, 0, 42],
                [17, False, 45, *SOUTH, 45, 0, 42],
                *original[2:],
            )
        )
        result = line(samples, NORTH, worker=45, hall=18)
        self.assertEqual(result["original_survivors"], 15)
        self.assertEqual(result["alive_with_other_return"], 1)
        with self.assertRaisesRegex(ValueError, "working miners"):
            line(samples, NORTH)

    def test_heavy_attack_controls_change_only_support_or_attackers(self):
        def group(key, ally):
            return [w for w in scenario(key)["front"] if w["ally"] == ally]

        heavy = group("mixed", False)
        self.assertEqual([w["kind"] for w in heavy], [109, 109, 109, 109, 107])
        self.assertEqual(group("melee", False), heavy[:-1])
        self.assertEqual(group("screened", False), heavy)
        guards = group("screened", True)
        self.assertEqual(guards[:-1], group("mixed", True))
        self.assertEqual((guards[-1]["kind"], guards[-1]["count"]), (83, 6))
        self.assertEqual([w["kind"] for w in group("single", False)], [105])
        self.assertEqual([w["kind"] for w in group("pair", False)], [105, 105])
        for actor, moved in zip(heavy, group("approach", False), strict=True):
            self.assertEqual(moved["kind"], actor["kind"])
            self.assertAlmostEqual(moved["dx"], actor["dx"] - 4)
            self.assertAlmostEqual(moved["dy"], actor["dy"] + 4)
        for key in ("mixed", "melee", "screened", "single", "pair", "approach"):
            self.assertEqual(scenario(key)["natural"], scenario("south")["natural"])

    def test_parallel_raid_adds_both_groups_after_initial_mining(self):
        spec = scenario("double")
        attackers = [w for w in spec["front"] if not w["ally"]]
        self.assertTrue(all(w["tick"] == 300 for w in attackers))
        self.assertEqual(
            [sum(w["count"] for w in attackers if w["kind"] == k) for k in (48, 51)],
            [20, 10],
        )
        self.assertEqual(sum(w["count"] for w in spec["front"] if w["kind"] == 84), 32)

    def test_return_trips_and_losses_follow_original_tags(self):
        def sample(*units, commands=()):
            return {"tick": 300, "units": units, "commands": commands}

        def worker(tag, base, target):
            return [tag, False, 84, *base, 40, 0, target]

        def order(source):
            return {"tags": [1, 2], "code": 1, "ability": 3666, "source": source}

        a = [41, False, 59, *NORTH, 100, 0, None]
        b = [42, False, 59, *SOUTH, 100, 0, None]
        original = [worker(i, NORTH, 41) for i in range(1, 17)]
        samples = [sample() for _ in range(76)]
        samples[4] = samples[75] = sample(a, b, *original)
        samples.append(
            sample(
                b,
                worker(1, SOUTH, 42),
                worker(2, SOUTH, 42),
                commands=[
                    {**order(7), "ability": 23, "code": 113},
                    {**order(7), "ability": 23, "tags": [1, 17]},
                    order(7),
                ],
            )
        )
        samples.append(
            sample(
                b,
                worker(1, NORTH, None),
                worker(17, NORTH, None),
                *original[2:],
                commands=[order(2**32 - 2)],
            )
        )
        result = line(samples, NORTH)
        self.assertFalse(result["hall_survived"])
        self.assertEqual(result["ordered_to_attack"], 1)
        self.assertEqual(result["first_attack_order"], 300)
        self.assertEqual(result["first_defensive_gather"], 300)
        self.assertEqual(result["original_survivors"], 15)
        self.assertEqual(result["lost_after_defensive_gather"], 1)
        self.assertEqual(result["lost_without_defensive_gather"], 0)
        self.assertEqual(result["reassigned_after_escape"], 2)
        self.assertEqual(result["alive_with_other_return"], 1)
        self.assertEqual(result["reentered"], 1)
        self.assertEqual(result["recall_arrivals"], 0)
        samples[76]["tick"] = 384
        samples[77]["tick"] = 388
        samples[75]["tick"] = 380
        cast = {"tags": [42], "code": 3, "ability": 3757}
        samples[75]["commands"] = [cast]
        self.assertEqual(line(samples, NORTH)["recall_arrivals"], 0)
        cast["code"] = 1
        cast["tags"] = [41]
        self.assertEqual(line(samples, NORTH)["recall_arrivals"], 0)
        cast["tags"] = [42]
        samples[75]["tick"] = 300
        samples[76:76] = [
            dict(sample(a, b, *original), tick=t) for t in range(304, 384, 4)
        ]
        result = line(samples, NORTH)
        self.assertEqual(result["recall_arrivals"], 2)
        self.assertEqual(result["first_recall_arrival"], 384)
        self.assertEqual(result["recall_survivors"], 1)
        samples[3] = sample(original[0])
        with self.assertRaisesRegex(ValueError, "working miners"):
            line(samples, NORTH)
        samples[3] = sample()
        original[0][7] = None
        with self.assertRaisesRegex(ValueError, "working miners"):
            line(samples, NORTH)
