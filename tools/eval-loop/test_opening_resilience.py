import unittest

from native_match import validate_loss_trace
from opening_resilience import (
    applicable_cases,
    fault,
    milestones,
    verify_prefix,
    worker_recovery,
)

INIT = "SUnitInitEvent"
BORN = "SUnitBornEvent"
DONE = "SUnitDoneEvent"
DIED = "SUnitDiedEvent"


class OpeningResilience(unittest.TestCase):
    def test_pin_random_before_skipping_a_builder_case(self):
        opening = {"requested": "Random", "race": "Protoss"}
        cases = ["site", "tech", "builder"]
        self.assertEqual(applicable_cases(opening, cases), ["site", "tech"])
        with self.assertRaisesRegex(ValueError, "Expected Random to draw Terran"):
            applicable_cases(opening, cases, "Terran")
        self.assertEqual(
            applicable_cases({**opening, "race": "Terran"}, cases, "Terran"),
            ["site", "builder"],
        )
        self.assertEqual(
            applicable_cases({**opening, "requested": "Protoss"}, cases, "Terran"),
            ["site", "tech"],
        )

    def test_only_a_new_completed_producer_and_its_unit_count(self):
        receipt = {"targets": [{"tag": 2**32 + 1}], "tick": 40, "verified_tick": 44}
        events = [
            (8, INIT, 1, 1, "Barracks", None),
            (10, INIT, 2, 1, "Barracks", None),
            (41, DIED, 1, None, "", None),
            (42, INIT, 3, 1, "Barracks", None),
            (44, DONE, 2, None, "", None),
            (48, BORN, 7, 1, "Marine", 2),
        ]

        def score():
            return milestones(events, 1, "Terran", "site", receipt)

        self.assertEqual(score(), (42, None, None))
        events.extend([(56, DONE, 3, None, "", None), (60, BORN, 8, 1, "Marine", 2)])
        self.assertEqual(score(), (42, 56, None))
        events.append((64, BORN, 9, 1, "Marine", 3))
        self.assertEqual(score(), (42, 56, 64))
        events.pop(2)
        with self.assertRaisesRegex(ValueError, "tracker"):
            score()

    def test_restore_paid_site_and_verify_loss_receipt(self):
        request = fault("Terran", "builder", 40)
        row = {
            **request,
            "targets": [{"tag": 5, "kind": 45, "progress": 1}],
            "verified_tick": 44,
            "observed_tick": 40,
        }
        with self.assertRaisesRegex(ValueError, "unfinished"):
            validate_loss_trace({"losses": [row]}, [request])
        row["foundation"] = {"tag": 3, "kind": 21, "progress": 0.4}
        validate_loss_trace({"losses": [row]}, [request])
        events = [
            (0, BORN, 5, 1, "SCV", None),
            (8, INIT, 3, 1, "Barracks", None),
            (41, DIED, 5, None, "", None),
            (50, DONE, 3, None, "", None),
            (60, BORN, 7, 1, "Marine", 3),
        ]
        self.assertEqual(milestones(events, 1, "Terran", "builder", row), (8, 50, 60))
        row["verified_tick"] = 48
        with self.assertRaisesRegex(ValueError, "receipt"):
            validate_loss_trace({"losses": [row]}, [request])
        with self.assertRaises(ValueError):
            fault("Zerg", "builder", 40)

    def test_drone_morphs_leave_the_roster_before_the_tracker_death(self):
        receipt = {
            "targets": [{"tag": i} for i in (1, 2, 3)],
            "kind": 104,
            "tick": 40,
            "verified_tick": 44,
        }
        events = [(0, BORN, i, 1, "Drone", None) for i in range(1, 6)]
        events.extend((41, DIED, i, None, "", None) for i in (1, 2, 3))
        events.extend((45, BORN, i, 1, "Drone", None) for i in (6, 7, 8))
        events.extend(
            [(48, BORN, 9, 1, "Zergling", None), (90, DIED, 5, None, "", None)]
        )
        _, third, army = milestones(events, 1, "Zerg", "workers", receipt)
        self.assertEqual((third, army), (45, 48))

        def frame(tick, tags):
            return {"tick": tick, "units": [[t, False, 104, 0, 0, 40] for t in tags]}

        samples = [frame(i, [1, 2, 3, 4]) for i in range(0, 44, 4)]
        samples += [frame(44, [4]), frame(48, [4, 6, 7, 8])]
        self.assertEqual(worker_recovery(samples, receipt, third), 48)
        samples[-1] = frame(48, [6, 7, 8])
        self.assertIsNone(worker_recovery(samples, receipt, third))
        self.assertIsNone(worker_recovery(samples, receipt, None))

    def test_tech_loss_needs_an_existing_warren_and_a_pool_dependent_birth(self):
        receipt = {"targets": [{"tag": 2}], "tick": 40, "verified_tick": 44}
        events = [
            (4, INIT, 2, 1, "SpawningPool", None),
            (12, DONE, 2, None, "", None),
            (16, INIT, 3, 1, "RoachWarren", None),
            (36, DONE, 3, None, "", None),
            (41, DIED, 2, None, "", None),
            (44, INIT, 4, 1, "SpawningPool", None),
            (48, BORN, 8, 1, "Queen", 7),
            (60, DONE, 4, None, "", None),
            (64, BORN, 9, 1, "Roach", 10),
        ]

        def score():
            return milestones(events, 1, "Zerg", "tech", receipt)

        self.assertEqual(score(), (44, 60, None))
        events.append((72, BORN, 11, 1, "Zergling", 10))
        self.assertEqual(score(), (44, 60, 72))
        events.pop(3)
        with self.assertRaisesRegex(ValueError, "Warren"):
            score()

    def test_match_the_observation_and_commands_through_the_loss(self):
        def run(tick):
            return {
                "study": {
                    "start": 4,
                    "frames": [
                        {
                            "tick": n,
                            "digest": "a",
                            "units": [],
                            "commands": [1] if n == tick else [],
                        }
                        for n in range(0, 17, 4)
                    ],
                },
                "loop_limit": 16,
                "end_tick": 16,
                "result": "Limit",
            }

        verify_prefix(run(None), run(12), 8)
        with self.assertRaisesRegex(ValueError, "divergence"):
            verify_prefix(run(None), run(8), 8)
        with self.assertRaisesRegex(ValueError, "race"):
            verify_prefix(run(None), {**run(None), "race": "Protoss"}, 8)
