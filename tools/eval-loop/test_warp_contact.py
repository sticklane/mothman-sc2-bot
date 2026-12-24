import unittest

from warp_contact import CASES, foundations, pulls, scenario


class ConstructionTests(unittest.TestCase):
    def test_no_instant_cannons(self):
        for key in CASES:
            spec = scenario(key)
            kinds = [w["kind"] for w in spec["front"]]
            self.assertNotIn(66, kinds)
            self.assertEqual(kinds.count(84), len(spec["warp"]))
            self.assertEqual(
                kinds.count(74),
                2 if key == "twice" else int(key in ("near", "guard", "back")),
            )
            self.assertEqual(
                kinds.count(48), 3 if key == "pack" else int(key == "marine")
            )
            if 74 in kinds or 48 in kinds:
                self.assertEqual(spec["warp"], scenario("pair")["warp"])
        a, b = scenario("double")["warp"]
        self.assertEqual(a[0], b[0])
        self.assertNotEqual(a[1:], b[1:])

    def test_only_kills_before_completion_count(self):
        plan = scenario("site")["warp"]
        orders = [[t, i, x, y] for i, (t, x, y) in enumerate(plan, 1)]
        game = {
            "end": 3200,
            "buildings": [
                [t + 10, 2, "PhotonCannon", x, y, done, dead, i]
                for (t, i, x, y), (done, dead) in zip(
                    orders, [(None, 2100), (2700, 2800), (None, None)], strict=True
                )
            ],
        }
        rows = foundations(plan, orders, game, 1)
        self.assertEqual(
            [r["state"] for r in rows], ["denied", "completed", "unfinished"]
        )
        with self.assertRaises(ValueError):
            foundations(plan, orders, game, 2)
        game["buildings"][0][3] += 1
        with self.assertRaises(ValueError):
            foundations(plan, orders, game, 1)
        game["buildings"].pop()
        with self.assertRaises(ValueError):
            foundations(plan, orders, game, 1)

    def test_no_simultaneous_builder_reuse(self):
        plan = scenario("double")["warp"]
        orders = [[t, 1, x, y] for t, x, y in plan]
        game = {
            "end": 3200,
            "buildings": [
                [t + 10, 2, "PhotonCannon", x, y, None, 2000, i]
                for i, (t, x, y) in enumerate(plan)
            ],
        }
        with self.assertRaisesRegex(ValueError, "reused"):
            foundations(plan, orders, game, 1)

    def test_only_accepted_miner_attacks(self):
        cmd = {"code": 1, "ability": 23, "target": 1, "tags": [2, 3]}
        frame = {
            "tick": 1832,
            "units": [[1, True, 66], [2, False, 84], [3, False, 73]],
            "commands": [cmd, dict(cmd, code=4), dict(cmd, target=2)],
        }
        self.assertEqual(list(pulls([frame])), [[1832, 1, [2]]])
