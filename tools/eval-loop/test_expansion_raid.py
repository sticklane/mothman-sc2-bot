import unittest

from expansion_raid import CASES, groups, scenario
from native_duel import validate_front_evidence


class ExpansionRaidTest(unittest.TestCase):
    def test_only_distant_squad_differs_in_parallel(self):
        single = scenario("line")
        both = scenario("parallel")
        extra = both["front"].pop(4)
        self.assertEqual(
            extra,
            {
                "tick": 144,
                "ally": True,
                "kind": 48,
                "count": 6,
                "dx": -77.5,
                "dy": 107.5,
            },
        )
        self.assertEqual(single, both)
        for case in CASES:
            spec = scenario(case)
            self.assertTrue(spec["advance"])
            self.assertEqual(
                sum(w["count"] for w in spec["front"] if w["kind"] == 45), 7
            )
            self.assertEqual({w["tick"] for w in spec["front"] if not w["ally"]}, {180})

    def test_growth_adds_only_a_third_town_hall(self):
        growth = scenario("growth")
        hall = growth["front"].pop(1)
        self.assertEqual(
            (hall["kind"], hall["ally"], hall["count"], hall["tick"]), (18, True, 1, 8)
        )
        self.assertEqual(growth, scenario("parallel"))

    def test_advance_requires_one_order_per_enemy(self):
        front = scenario("line")["front"]
        evidence = {
            "focus": False,
            "spawned": 6,
            "observed": 6,
            "front_spawned": 21,
            "issued": 6,
            "burrowed_frames": 0,
        }
        validate_front_evidence(evidence, front, advance=True)
        for count in (0, 5, 7, True):
            with self.assertRaises(ValueError):
                validate_front_evidence(
                    evidence | {"issued": count}, front, advance=True
                )
        with self.assertRaises(ValueError):
            validate_front_evidence(evidence, front)

    def test_idle_workers_and_absent_attack_do_not_count(self):
        units = [[1, False, 18, 123], [2, False, 18, 96], [3, False, 49, 55]]
        tags = list(range(10, 17))
        units.extend([tag, False, 45, 100] for tag in tags)
        commands = [
            {"ability": 3666, "target": tag + 100, "code": 1, "tags": [tag]}
            for tag in tags
        ]
        snapshot = {"units": units, "tick": 168, "commands": commands}
        self.assertEqual(groups([snapshot], "line"), (set(tags), {3}))
        with self.assertRaises(ValueError):
            groups([snapshot], "parallel")
        commands[0]["code"] = 2
        with self.assertRaises(ValueError):
            groups([snapshot], "line")
