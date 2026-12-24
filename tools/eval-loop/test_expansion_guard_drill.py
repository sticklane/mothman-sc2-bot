import unittest

from expansion_guard_drill import CASES, SOUTH, rebuilds, response, scenario


def sample(tick, *, seen=0, commands=(), extra=()):
    x, y = SOUTH
    guards = [[tag, False, 73, x, y] for tag in (1, 2)]
    enemies = [[tag + 10, True, 48, x + 6, y] for tag in range(seen)]
    return {"tick": tick, "units": [*guards, *enemies, *extra], "commands": commands}


def order(*tags, point=SOUTH, code=1, queue=False):
    return {"ability": 23, "code": code, "tags": tags, "point": point, "queue": queue}


class GuardTest(unittest.TestCase):
    def test_cases_cross_guard_size_with_the_same_mining_setup(self):
        common = []
        for key, (guards, size) in CASES.items():
            waves = scenario(key)["front"]
            common.append([w for w in waves if w["tick"] < 296])
            self.assertEqual(
                {w["kind"]: w["count"] for w in waves if w["tick"] == 296}, guards
            )
            raid = {w["kind"]: w["count"] for w in waves if not w["ally"]}
            self.assertEqual(raid, {48: size - 2, 51: 2})
        self.assertTrue(all(row == common[0] for row in common))
        self.assertEqual(len(CASES), 8)

    def test_first_sighting_differs_from_peak_and_only_accepted_returns_count(self):
        rows = [
            sample(300, commands=[order(1, 2, point=[30, 68])]),
            sample(
                328, seen=1, commands=[order(1, 2, code=2), order(1, 2, queue=True)]
            ),
            sample(332, seen=2, commands=[order(1)]),
            sample(336, seen=8, commands=[order(1, 3)], extra=[[3, False, 73, *SOUTH]]),
        ]
        rows[-1]["units"].pop(1)
        self.assertEqual(
            response(rows, {73: 2}),
            {
                "first_contact": 328,
                "peak_visible": 8,
                "sent_away": 2,
                "first_return_order": 332,
                "redirected": 1,
                "guard_survivors": 1,
            },
        )

    def test_rebuild_orders_do_not_imply_a_replacement_survived(self):
        def hall(tag):
            return [tag, False, 59, *SOUTH, 100]

        build = {**order(3), "ability": 880}
        rejected = {**build, "code": 2}
        elsewhere = {**build, "point": [10, 10]}
        frames = [
            sample(300, extra=[hall(7)]),
            sample(320, seen=3, commands=[build, rejected, elsewhere]),
            sample(328, extra=[hall(8)]),
            sample(340, commands=[build]),
            sample(356, extra=[hall(9)]),
        ]
        self.assertEqual(
            rebuilds(frames, SOUTH),
            {
                "first_missing": 320,
                "orders": [
                    {"tick": 320, "visible_attackers": 3},
                    {"tick": 340, "visible_attackers": 0},
                ],
                "foundations": 2,
                "replacements_lost": 1,
            },
        )
        with self.assertRaisesRegex(ValueError, "original Nexus"):
            rebuilds([sample(300)], SOUTH)

    def test_held_position_is_not_a_return(self):
        rows = [sample(300), sample(320, seen=4, commands=[order(1, 2)])]
        result = response(rows, {73: 2})
        self.assertEqual(result["sent_away"], 0)
        self.assertIsNone(result["first_return_order"])
        self.assertEqual(result["redirected"], 0)

    def test_missing_guards_or_invisible_raid_is_not_a_defense(self):
        with self.assertRaisesRegex(ValueError, "starting guards"):
            response([sample(300, seen=1)], {73: 3, 74: 1})
        with self.assertRaisesRegex(ValueError, "no visible attack"):
            response([sample(300)], {73: 2})
