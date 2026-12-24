import unittest

from expansion_guard_drill import START, response
from mineral_route_drill import BASE, CASES, HOME, scenario


class MineralRouteTests(unittest.TestCase):
    def test_single_expansion_and_fixed_raider_composition(self):
        for key, (guards, marines, offset) in CASES.items():
            waves = scenario(key)["front"]
            hall, miners = waves[:2]
            self.assertEqual([HOME[0] + hall["dx"], HOME[1] + hall["dy"]], BASE)
            self.assertEqual(
                [(w["kind"], w["count"]) for w in waves if w["ally"]],
                [(59, 1), (84, 16)] + ([(73, guards)] if guards else []),
            )
            self.assertLess(miners["tick"], START)
            self.assertEqual(
                [
                    (w["kind"], w["count"], w["dx"] + HOME[0])
                    for w in waves
                    if not w["ally"]
                ],
                [(48, marines, 95 + offset), (51, 2, 96 + offset)],
            )

    def test_contact_at_new_line_can_have_no_guards(self):
        frames = [{"tick": START, "units": [[3, True, 48, *BASE]], "commands": []}]
        self.assertEqual(response(frames, {}, BASE)["first_contact"], START)
        with self.assertRaisesRegex(ValueError, "visible attack"):
            response(frames, {}, HOME)
