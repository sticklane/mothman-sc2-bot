import unittest

from rush_screen import CASES, contact, first_exchange, renewed_attack, scenario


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

    def test_renewed_attack_tracks_actual_departure_and_same_unit(self):
        move = {
            "source": 2,
            "tags": [1],
            "ability": 16,
            "code": 1,
            "target": None,
            "point": [84, 50],
        }
        attack = move | {"ability": 23, "point": [72, 50]}

        def frame(tick, x, command):
            return {
                "tick": tick,
                "commands": [command],
                "units": [
                    [1, False, 105, x, 50, 35],
                    [2, False, 105, 80, 50, 35],
                    [3, False, 110, 95, 50, 120],
                    [4, True, 110, 74, 50, 145],
                ],
            }

        frames = [frame(3200, 78, move)]
        for invalid in (
            {"queue": True},
            {"point": [123, 100]},
            {"code": 6},
            {"tags": [2]},
            {"source": 5},
        ):
            self.assertIsNone(
                renewed_attack(frames + [frame(3240, 83, attack | invalid)], 105, 3200)
            )
        self.assertIsNone(renewed_attack(frames + [frame(3240, 78, attack)], 105, 3200))
        frames.append(frame(3240, 83, attack | {"tags": [1, 2]}))
        self.assertEqual(
            renewed_attack(frames, 105, 3200),
            {
                "withdrew": 3200,
                "tick": 3240,
                "returning": 1,
                "ordered": {105: 2},
                "nearest_other_fighter": 23,
            },
        )
        self.assertIsNone(renewed_attack(frames, 105, 3240))
        self.assertIsNone(renewed_attack(frames, 105, None))
