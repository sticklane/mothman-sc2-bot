import json
import unittest

from worker_contact import contact


def probe(tag=1, x=0.0, hp=40.0, target=None):
    return [tag, False, 84, x, 0.0, hp, 0.0, target]


def drone(x=0.6, tag=2):
    return [tag, True, 104, x, 0.0, 40.0, 0.0, None]


def command(ability, tags, *, target=None, point=None, code=1):
    return {
        "ability": ability,
        "tags": tags,
        "target": target,
        "point": point,
        "code": code,
    }


def sample(tick, *units, commands=(), cell=2):
    return {
        "tick": tick,
        "units": units,
        "commands": commands,
        "enemy_cells": [[2, cell]],
    }


class WorkerContact(unittest.TestCase):
    def test_damage_at_expansion_identifies_the_actual_builder_before_the_window(self):
        hall = [8, False, 59, 0.0, 2.0, 200.0, 0.0, None]
        for actor, point, code, order in [
            (1, [0, 2], 1, 90),
            (3, [0, 2], 1, None),
            (1, [10, 2], 1, None),
            (1, [0, 2], 2, None),
        ]:
            frames = [
                sample(90, commands=[command(880, [actor], point=point, code=code)]),
                sample(100, hall, probe(), drone()),
                sample(104, hall, probe(hp=35), drone()),
            ]
            report = contact(
                iter(frames), {"worker_targets": [[100, 2, 1]]}, start=104, end=104
            )
            site = report["first_hit"]["site"]
            self.assertEqual((site["hall_tag"], site["victim_build_order"]), (8, order))

    def test_gather_stops_damage_credit_and_attack_can_change_worker(self):
        frames = [
            sample(100, probe(), probe(3), drone()),
            sample(104, probe(), probe(3), drone()),
            sample(108, probe(hp=35), probe(3), drone()),
            sample(112, probe(hp=35), probe(3, hp=35), drone()),
        ]
        evidence = {
            "worker_targets": [[100, 2, 1]],
            "worker_walk_orders": [[104, 80, 2, 3666, 7], [108, 80, 2, 23, 3]],
        }
        report = contact(frames, evidence, start=100, end=112)
        self.assertEqual(report["first_hit"]["worker_tag"], 3)
        self.assertEqual(report["first_hit"]["tick"], 112)

    def test_hurt_miner_and_helper_disengage_and_resume_mining(self):
        hall = [8, False, 59, 0.0, 1.0, 2000.0, 0.0, None]
        frames = [
            sample(100, probe(), probe(3), drone()),
            sample(
                104,
                probe(hp=35),
                probe(3),
                drone(),
                commands=[command(23, [3, 1], point=[0.6, 0.0])],
            ),
            sample(
                108,
                probe(hp=35, target=2),
                probe(3, target=2),
                drone(1.4),
                commands=[command(3666, [1, 3], target=7)],
            ),
            sample(112, probe(hp=35, target=2), probe(3, target=7)),
            sample(116, probe(hp=35, target=7), probe(3, target=8), hall),
            sample(120, probe(hp=35, target=8), probe(3, target=7), hall),
        ]
        result = contact(
            iter(frames), {"worker_targets": [[100, 2, 1]]}, start=104, end=120
        )
        self.assertEqual(result["actor_tag"], 2)
        self.assertEqual(result["first_worker_target"], {"tick": 100, "worker_tag": 1})
        self.assertEqual(result["first_hit"]["damage"], 5)
        self.assertEqual(result["first_hit"]["previous_tick"], 100)
        self.assertAlmostEqual(result["first_hit"]["distance"], 0.6)
        self.assertEqual(result["first_worker_defense"]["worker_tags"], [1, 3])
        self.assertEqual(result["first_step_away"]["tick"], 108)
        self.assertEqual(
            result["responders"],
            [
                {
                    "worker_tag": 1,
                    "last_defense_tick": 104,
                    "first_gather_tick": 108,
                    "observed_gather_target": {"tick": 116, "target": 7},
                    "observed_hall_return_target": {"tick": 120, "hall_tag": 8},
                },
                {
                    "worker_tag": 3,
                    "last_defense_tick": 104,
                    "first_gather_tick": 108,
                    "observed_gather_target": {"tick": 112, "target": 7},
                    "observed_hall_return_target": {"tick": 116, "hall_tag": 8},
                },
            ],
        )
        json.dumps(result, allow_nan=False)

    def test_passing_scout_with_unrelated_damage_and_rejected_defense(self):
        result = contact(
            [
                sample(100, probe(), drone()),
                sample(
                    104,
                    probe(hp=35),
                    drone(1.5),
                    commands=[command(23, [1], target=2, code=2)],
                ),
            ],
            {"withdrawals": [[100, 2, [6, 0]]]},
            start=100,
            end=104,
        )
        for key in (
            "first_worker_target",
            "first_hit",
            "first_worker_defense",
            "first_step_away",
        ):
            self.assertIsNone(result[key])
        self.assertEqual(result["actor_tag"], 2)
        self.assertEqual(result["attack_orders"], [])

    def test_hurt_worker_running_away_does_not_count_as_drone_withdrawal(self):
        result = contact(
            [
                sample(100, probe(), drone()),
                sample(104, probe(hp=35), drone()),
                sample(108, probe(x=-1.0, hp=35), drone()),
            ],
            {"worker_targets": [[100, 2, 1]]},
            start=100,
            end=108,
        )
        self.assertEqual(result["first_hit"]["tick"], 104)
        self.assertIsNone(result["first_step_away"])

    def test_fog_missing_sample_and_post_observation_order_do_not_prove_damage(self):
        samples = [
            sample(100, probe(), drone()),
            sample(104, probe(hp=35), drone(), cell=1),
            sample(112, probe(hp=30), drone()),
            sample(116, probe(hp=25), drone()),
        ]
        for end, target in ((104, 100), (112, 100), (116, 116)):
            with self.subTest(end=end, target=target):
                result = contact(
                    samples, {"worker_targets": [[target, 2, 1]]}, start=100, end=end
                )
                self.assertIsNone(result["first_hit"])

    def test_retarget_only_takes_effect_after_its_tick(self):
        result = contact(
            [
                sample(100, probe(), probe(3), drone()),
                sample(104, probe(), probe(3, hp=35), drone()),
                sample(108, probe(), probe(3, hp=30), drone()),
            ],
            {"worker_targets": [[100, 2, 1], [104, 2, 3]]},
            start=100,
            end=108,
        )
        self.assertEqual(result["first_worker_target"]["worker_tag"], 1)
        self.assertEqual(result["first_hit"]["worker_tag"], 3)
        self.assertEqual(result["first_hit"]["tick"], 108)

    def test_multiple_drones_are_out_of_scope(self):
        with self.assertRaisesRegex(ValueError, "one Drone"):
            contact(
                [sample(100, probe(), drone(), drone(tag=4))], {}, start=100, end=100
            )

    def test_unrelated_drones_discovered_later_do_not_replace_scout(self):
        frames = [
            sample(100, probe(), drone()),
            sample(104, probe(hp=35), drone()),
            sample(200, drone(tag=4), drone(tag=5)),
        ]
        report = contact(frames, {"worker_targets": [[100, 2, 1]]}, start=100, end=200)
        self.assertEqual(report["actor_tag"], 2)
        self.assertEqual(report["first_hit"]["tick"], 104)
        with self.assertRaisesRegex(ValueError, "one Drone"):
            contact(frames, {"worker_targets": [[100, 2, 1], [200, 4, 1]]}, start=100, end=200)
