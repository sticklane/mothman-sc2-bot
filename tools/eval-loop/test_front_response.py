import unittest

from front_response import analyze, reserve_retention


def unit(tag, kind, x, *, enemy=False):
    return [tag, enemy, kind, x, 0, 35, 0, None]


def frame(tick, units, commands=(), cells=()):
    return {
        "tick": tick,
        "units": units,
        "commands": commands,
        "enemy_cells": cells,
    }


def attack(*tags, **changes):
    return {
        "source": 2,
        "ability": 23,
        "code": 1,
        "target": None,
        "queue": False,
        "tags": tags,
        "point": [3, 0],
        **changes,
    }


class FrontResponseTests(unittest.TestCase):
    def test_reserve_tracks_new_local_tags_and_precontact_attack_orders(self):
        old = unit(1, 105, 50)
        local = unit(2, 105, 3)
        other_local = unit(3, 105, 4)
        front = unit(4, 105, 50)
        raider = unit(5, 105, 5, enemy=True)
        samples = [
            frame(4, [old]),
            frame(
                8,
                [unit(1, 105, 4), local, other_local, front, raider],
                [
                    attack(1, 2, 4, point=[30, 0]),
                    attack(3, code=2, point=[30, 0]),
                    attack(3),
                ],
                cells=[(5, 1)],
            ),
            frame(12, [local, unit(3, 105, 15)], [attack(2, point=[30, 0])]),
            frame(16, [local, other_local], [attack(2, point=[30, 0])]),
        ]
        result = reserve_retention(samples, (0, 0), 105, 4, 16)
        self.assertEqual(result["spawned_tags"], [2, 3])
        self.assertEqual(result["retained_tags"], [2])
        self.assertIsNone(result["first_contact_tick"])
        self.assertEqual(
            result["long_attack_orders"],
            [
                {"tick": 8, "tags": [2], "target_distance": 30},
                {"tick": 12, "tags": [2], "target_distance": 30},
            ],
        )

        samples[2]["units"].append(raider)
        result = reserve_retention(samples, (0, 0), 105, 4, 16)
        self.assertEqual(result["first_contact_tick"], 12)
        self.assertEqual(
            result["long_attack_orders"],
            [
                {"tick": 8, "tags": [2], "target_distance": 30},
            ],
        )

    def test_reserve_requires_complete_observations(self):
        samples = [frame(4, []), frame(12, [])]
        with self.assertRaisesRegex(ValueError, "missing"):
            reserve_retention(samples, (0, 0), 105, 4, 12)
        samples.insert(1, {"tick": 8, "commands": []})
        with self.assertRaisesRegex(ValueError, "units and commands"):
            reserve_retention(samples, (0, 0), 105, 4, 12)

    def test_distinguishes_raid_contact_orders_and_arrivals(self):
        hall = unit(1, 59, 0)
        local = unit(2, 73, 10)
        raider = unit(9, 49, 6, enemy=True)
        observer = unit(10, 82, 2, enemy=True)
        samples = [
            frame(4, [hall, local, raider, observer], cells=[(9, 1), (10, 2)]),
            frame(
                8,
                [
                    hall,
                    local,
                    raider,
                    unit(3, 74, 30),
                    unit(4, 83, 40),
                    unit(5, 77, 32),
                    unit(6, 76, 28),
                    unit(7, 73, 21),
                ],
                [
                    attack(3, 7),
                    attack(4, code=2),
                    attack(5, queue=True),
                    attack(6, point=[30, 0]),
                ],
            ),
            frame(12, [hall, local, raider, unit(3, 74, 18), unit(7, 73, 9)]),
            frame(16, [hall, unit(3, 74, 12), unit(7, 73, 9)]),
        ]
        host = {
            "player_id": 1,
            "end_tick": 16,
            "checkpoints": [
                {"tick": t, "bases": [{"base": 1, "assigned": n}]}
                for t, n in [(4, 8), (12, 0), (16, 6)]
            ],
        }
        game = {
            "kills": [
                [11, 1, "Probe", 2, 2, "Reaper", False],
                [12, 2, "SCV", 2, 2, "Stalker", False],
                [13, 1, "Probe", 20, 20, "Reaper", False],
            ]
        }
        result = analyze(host, samples, game, (0, 0))
        self.assertEqual(result["first_contact_tick"], 8)
        self.assertEqual(result["last_contact_tick"], 12)
        self.assertEqual(result["first_contact_tags"], [9])
        self.assertEqual(result["local_defenders"], [2])
        self.assertEqual(result["other_arrivals"], [{"tag": 7, "arrival_tick": 12}])
        self.assertEqual(result["first_recall_tick"], 8)
        self.assertEqual(result["first_recalled_arrival_tick"], 16)
        self.assertEqual(
            result["recalls"],
            [
                {
                    "tag": 3,
                    "kind": 74,
                    "order_tick": 8,
                    "order_distance": 30,
                    "arrival_tick": 16,
                }
            ],
        )
        self.assertEqual(result["worker_losses"], 1)
        self.assertEqual(result["worker_loss_ticks"], [11])
        self.assertEqual(result["mining"]["assignment_rebound_tick"], 16)

    def test_historical_point_orders_and_unobserved_arrival(self):
        command = attack(
            1, action="UnitCommand { ability: 23, target: Point { x: 0, y: 2 } }"
        )
        del command["point"]
        samples = [
            frame(4, [unit(1, 48, 33), unit(2, 105, 2, enemy=True)], [command]),
            frame(8, [unit(1, 48, 15)]),
        ]
        result = analyze(
            {"player_id": 2, "end_tick": 8}, samples, {"kills": []}, (0, 0)
        )
        self.assertEqual(result["first_contact_tick"], 4)
        self.assertEqual(result["first_recall_tick"], 4)
        self.assertIsNone(result["recalls"][0]["arrival_tick"])
        self.assertIsNone(result["mining"]["assignment_rebound_tick"])

    def test_no_visible_raid_retains_local_tracker_deaths(self):
        host = {"player_id": 1, "end_tick": 4}
        game = {"kills": [[4, 1, "Drone", 1, 1, "Phoenix", False]]}
        samples = [frame(4, [unit(5, 78, 5, enemy=True)])]
        result = analyze(host, samples, game, (0, 0))
        self.assertIsNone(result["first_contact_tick"])
        self.assertIsNone(result["mining"])
        self.assertEqual(result["recalls"], [])
        self.assertEqual(result["worker_losses"], 1)


if __name__ == "__main__":
    unittest.main()
