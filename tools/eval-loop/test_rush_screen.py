import unittest

from rush_screen import CASES, contact, first_exchange, scenario


class RushScreen(unittest.TestCase):
    def test_opening_uses_only_naturally_produced_attackers(self):
        queens = scenario("queens")["front"]
        self.assertEqual([w["kind"] for w in queens], [137, 126])
        for case in CASES:
            waves = scenario(case)["front"]
            self.assertTrue(all(not w["ally"] for w in waves))
            self.assertEqual([w for w in waves if w["kind"] in (137, 126)], queens)
            self.assertEqual(
                [w["tick"] for w in waves], sorted(w["tick"] for w in waves)
            )
            self.assertEqual(
                sum(w["count"] for w in waves if w["kind"] == 98),
                int(case in ("spine", "both")),
            )
            self.assertEqual(
                sum(w["count"] for w in waves if w["kind"] == 110),
                3 if case in ("roaches", "both") else 0,
            )

    def test_same_place_and_frame_and_live_units_only(self):
        ling = [1, False, 105, 71, 51, 35]
        queen = [2, True, 126, 72, 50, 175]
        samples = [
            {"tick": 3200, "units": [ling]},
            {"tick": 3204, "units": [queen, [3, False, 105, 94, 74, 35]]},
            {"tick": 3208, "units": [queen, ling[:-1] + [0]]},
        ]
        self.assertEqual(contact(samples, 105), (None, [], []))
        samples.append({"tick": 3212, "units": [queen, ling]})
        self.assertEqual(contact(samples, 105), (3212, [126], [1]))
        self.assertEqual(contact(samples, 48), (None, [], []))

    def test_no_credit_for_censored_window_or_earlier_death(self):
        game = {
            "end": 3872,
            "kills": [
                [3199, 2, "Drone"],
                [3200, 2, "Zergling"],
                [3871, 1, "Queen"],
                [3872, 2, "Roach"],
            ],
        }
        self.assertEqual(
            first_exchange(game, 2, 3200),
            {"own": {"Zergling": 1}, "enemy": {"Queen": 1}},
        )
        self.assertIsNone(first_exchange(game, 2, None))
        self.assertIsNone(first_exchange(game, 2, 3204))
