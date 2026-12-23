import unittest

from check_larva import compare, request, snapshots


def row(tick):
    return {
        "tick": tick,
        "workers_with_orders": 16,
        "observed_workers": 15,
        "minerals": 100,
        "supply_halves": 3,
        "open_producers": [10, 12],
        "unrestricted": [10],
        "purchase": "worker",
        "accepted_producers": [10],
        "goal_features": [0.0] * 28,
        "activations": [0.9, 0.0, 0.0, 0.0, 0.0, 0.3],
        "flow": [0.6, 0.0, 0.4],
        "larva": {
            "ally_supply": 3.0,
            "ally_value": 300.0,
            "safe_supply": 6.0,
            "survival_value_floor": 500.0,
            "early_survival_deficit": True,
            "worker_deficit": 1,
            "quota": 1,
            "raw_fraction": 0.7,
            "effective_fraction": 0.25,
            "proposal": [],
        },
    }


def ref(tick):
    return {
        "name": str(tick),
        "inputs": {
            "worker_goal": 0.9,
            "army_goal": 0.3,
            "flow_workers": 0.6,
            "flow_army": 0.4,
        },
        "expected": {"raw_fraction": 0.7, "effective_fraction": 0.25, "drones": 0},
    }


class CheckLarva(unittest.TestCase):
    def test_effective_population_and_half_supply(self):
        values = request(row(100))["inputs"]
        self.assertEqual(values["workers"], 16)
        self.assertEqual(values["free_supply"], 1.5)
        self.assertNotIn("worker_goal", values)

    def test_count_only_accepted_workers(self):
        rows = [row(t) for t in (100, 104, 108)]
        rows[0]["purchase"] = "army"
        rows[1]["accepted_producers"] = []
        result = compare(rows, [ref(r["tick"]) for r in rows])
        counts = result["counts"]
        self.assertEqual(counts["worker_opportunities"], 3)
        self.assertEqual(counts["worker_purchases"], 1)
        self.assertEqual(counts["changed_purchases"], 1)
        self.assertEqual(result["first_change"]["tick"], 108)

    def test_reject_reference_or_producer_drift(self):
        for key, value in (
            ("quota", 0),
            ("proposal", [12]),
            ("effective_fraction", 0.24),
        ):
            case = row(100)
            case["larva"][key] = value
            with self.assertRaises(ValueError):
                compare([case], [ref(100)])
        for key, value in (
            ("accepted_producers", [12]),
            ("open_producers", [12, 10]),
            ("flow", [0.6, 0.0, 0.41]),
            ("tick", 104),
        ):
            case = row(100)
            case[key] = value
            with self.assertRaises(ValueError):
                compare([case], [ref(100)])

    def test_reject_missing_frames_wrong_models_and_different_control(self):
        base = {"status": "verified", "race": "Zerg", "completed": 100, "end_tick": 108}
        report = dict(**base, model_sha256={"neural": "a"}, shadow=[row(100), row(104)])
        hashes = report["model_sha256"]
        self.assertEqual(len(snapshots(report, hashes, base)), 2)
        for bad in (
            dict(report, shadow=[]),
            dict(report, shadow=[row(104)]),
            dict(report, model_sha256={}),
            dict(report, race="Terran"),
        ):
            with self.assertRaises(ValueError):
                snapshots(bad, hashes)
        with self.assertRaisesRegex(ValueError, "differs"):
            snapshots(report, hashes, dict(base, end_tick=112))
