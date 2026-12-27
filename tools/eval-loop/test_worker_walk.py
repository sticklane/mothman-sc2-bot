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
            validate_worker_walk(dict(proof, worker_walk_orders=[[2012, *order[1:]]]), plan)
        with self.assertRaises(ValueError):
            validate_worker_walk(dict(proof, worker_walk_observed=[[2024, *sample[1:]]]), plan)
