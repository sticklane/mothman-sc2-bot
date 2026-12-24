import unittest

from evacuation_drill import NORTH, SOUTH, line, scenario


class EvacuationTests(unittest.TestCase):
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
            sample(b, worker(1, SOUTH, 42), worker(2, SOUTH, 42), commands=[order(7)])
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
        self.assertEqual(result["original_survivors"], 15)
        self.assertEqual(result["reassigned_after_escape"], 2)
        self.assertEqual(result["alive_with_other_return"], 1)
        self.assertEqual(result["reentered"], 1)
        samples[3] = sample(original[0])
        with self.assertRaisesRegex(ValueError, "working miners"):
            line(samples, NORTH)
        samples[3] = sample()
        original[0][7] = None
        with self.assertRaisesRegex(ValueError, "working miners"):
            line(samples, NORTH)
