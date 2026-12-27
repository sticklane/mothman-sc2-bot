import unittest

from native_duel import validate_worker_walk
from worker_walk import scenario


class WorkerWalk(unittest.TestCase):
    def test_contact_arms_have_identical_wave_positions_and_times(self):
        control = scenario("contact")
        treatment = scenario("mineral-walk-contact")
        walk = treatment.pop("worker_walk")
        self.assertEqual(control, treatment)
        self.assertEqual(len(control["front"]), 15)
        self.assertEqual([row["spawn"] for row in walk], [2008, 2020])
        self.assertEqual(sum(len(row["cycles"]) for row in walk), 7)

    def test_evidence_requires_scheduled_action_and_next_observation(self):
        plan = scenario("mineral-walk-contact")["worker_walk"]
        order = [2016, 2008, 1, 3666, 2]
        sample = [2020, 1, 1183, 2, 0.15]
        proof = {"worker_walk_orders": [order], "worker_walk_observed": [sample]}
        self.assertEqual(validate_worker_walk(proof, plan), [order])
        with self.assertRaises(ValueError):
            validate_worker_walk(
                dict(proof, worker_walk_orders=[[2012, *order[1:]]]), plan
            )
        with self.assertRaises(ValueError):
            validate_worker_walk(
                dict(proof, worker_walk_observed=[[2024, *sample[1:]]]), plan
            )

    def test_reactive_gather_defines_return_clock_and_allows_no_hit(self):
        plan = [{"spawn": 2000, "cycles": [], "after_hit": 12}]
        self.assertEqual(validate_worker_walk({}, plan), [])
        for gather in (2008, 2012, 2064):
            with self.subTest(gather=gather):
                orders = [[gather, 2000, 1, 3666, 2], [gather + 12, 2000, 1, 23, 3]]
                samples = [
                    [gather + 4, 1, 1183, 2, 0.15],
                    [gather + 16, 1, 3674, 3, 0.1],
                ]
                proof = {"worker_walk_orders": orders, "worker_walk_observed": samples}
                self.assertEqual(validate_worker_walk(proof, plan), orders)

    def test_reactive_receipts_cannot_start_early_repeat_or_change_actor(self):
        plan = [{"spawn": 2000, "cycles": [], "after_hit": 12}]
        gather = [2020, 2000, 1, 3666, 2]
        attack = [2032, 2000, 1, 23, 3]
        for orders in (
            [[2004, *gather[1:]]],
            [[2019, *gather[1:]]],
            [attack],
            [gather, [2028, *attack[1:]]],
            [gather, [2032, 2000, 9, 23, 3]],
            [gather, attack, [2044, *gather[1:]]],
        ):
            with self.subTest(orders=orders), self.assertRaises(ValueError):
                validate_worker_walk({"worker_walk_orders": orders}, plan)
        with self.assertRaises(ValueError):
            validate_worker_walk(
                {
                    "worker_walk_orders": [gather, attack],
                    "worker_walk_observed": [[2028, 1, 1183, 2, 0.15]],
                },
                plan,
            )

    def test_reactive_plan_rejects_bad_duration_and_fixed_cycles(self):
        plan = {"spawn": 2000, "cycles": [], "after_hit": 12}
        for duration in (0, -4, 5, 12.0, True):
            with self.subTest(duration=duration), self.assertRaises(ValueError):
                validate_worker_walk({}, [dict(plan, after_hit=duration)])
        with self.assertRaises(ValueError):
            validate_worker_walk({}, [dict(plan, cycles=[[2020, 2032]])])

    def test_fixed_and_reactive_drones_can_share_a_wave_fixture(self):
        plan = [
            {"spawn": 2000, "cycles": [], "after_hit": 12},
            {"spawn": 2008, "cycles": [[2024, 2040]]},
        ]
        orders = [
            [2020, 2000, 1, 3666, 10],
            [2024, 2008, 2, 3666, 10],
            [2032, 2000, 1, 23, 11],
            [2040, 2008, 2, 23, 11],
        ]
        self.assertEqual(
            validate_worker_walk({"worker_walk_orders": orders}, plan), orders
        )
        shared_actor = [row[:2] + [1] + row[3:] for row in orders]
        with self.assertRaises(ValueError):
            validate_worker_walk({"worker_walk_orders": shared_actor}, plan)
