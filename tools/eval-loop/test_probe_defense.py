import unittest

from native_duel import validate_front_evidence
from probe_defense import peak_focus, scenario


class ProbeDefense(unittest.TestCase):
    def test_only_second_group_moves_in_time(self):
        shared = scenario("shared")
        front = shared["front"]
        self.assertEqual(len(front), 15)
        self.assertEqual(front[:2], scenario("scouts")["front"])
        self.assertEqual(front[2:], scenario("pack")["front"])
        self.assertEqual([w["tick"] for w in front[:3]], [864, 876, 1608])
        self.assertEqual(shared["worker_focus"], "worker")
        for case, delay in (("early", -128), ("late", 128)):
            self.assertEqual(
                scenario(case)["front"],
                front[:2] + [dict(w, tick=w["tick"] + delay) for w in front[2:]],
            )
        self.assertEqual(scenario("nearest"), dict(scenario("advance"), focus=True))
        for case in ("early", "late", "pack"):
            self.assertEqual(
                scenario("nearest-" + case)["front"], scenario(case)["front"]
            )
        self.assertNotIn("worker_focus", scenario("advance"))
        with self.assertRaises(ValueError):
            scenario("wrong")

    def test_pure_pull_needs_orders_from_workers(self):
        rows = [[872, 11, 42, 84], [884, 12, 42, 84]]
        evidence = {
            "focus": False,
            "worker_focus": "worker",
            "worker_focus_targets": rows,
            "spawned": 2,
            "observed": 2,
            "front_spawned": 2,
            "burrowed_frames": 0,
            "issued": 4,
        }
        front = scenario("scouts")["front"]
        validate_front_evidence(evidence, front, advance=True, worker_focus="worker")
        too_early = dict(evidence, worker_focus_targets=[rows[0], [876, 12, 42, 84]])
        with self.assertRaises(ValueError):
            validate_front_evidence(
                too_early, front, advance=True, worker_focus="worker"
            )
        for invalid in (
            [dict(w, kind=73) for w in front],
            [dict(w, tick=880) for w in front],
        ):
            with self.assertRaises(ValueError):
                validate_front_evidence(
                    evidence, invalid, advance=True, worker_focus="worker"
                )

    def test_focus_is_scoped_to_one_tick_and_target(self):
        self.assertEqual(peak_focus({}), 0)
        rows = [[8, 1, 5], [8, 2, 5], [8, 2, 5], [8, 3, 6], [12, 4, 5]]
        self.assertEqual(peak_focus({"worker_targets": rows}), 2)
        self.assertEqual(
            peak_focus({"worker_focus_targets": [[*row, 84] for row in rows]}), 2
        )
