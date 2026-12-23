import unittest
from copy import deepcopy

from supply_comparison import compare


def report():
    return {
        "map": "fixture",
        "map_sha256": "abc",
        "binary_sha256": "def",
        "seed": 7,
        "caps": [540, 260, 900],
        "started": 12,
        "race": "Terran",
        "requested": "Random",
        "first_supply": {"completed": 8},
        "first_production": {"completed": 12},
        "spawning_pool": None,
        "first_army": {
            "kind": 48,
            "count": 1,
            "accepted": 16,
            "observed": 20,
            "completed": 40,
        },
        "fronts": [],
        "recover_workers": True,
        "status": "verified",
        "end_tick": 120,
        "completed": 120,
        "workers": 23,
        "worker_orders": 11,
        "food_cap": 31,
        "second_cycle": {
            "started": 44,
            "workers_before": 22,
            "orders_before": 10,
            "demand_halves": 4,
            "worker_tag": 3,
            "worker_accepted": 88,
            "army": {
                "kind": 48,
                "count": 1,
                "accepted": 84,
                "observed": 88,
                "completed": 120,
                "completed_tags": [5],
            },
            "supply": {
                "accepted": 44,
                "observed": 48,
                "completed": 84,
                "start_cap": 23,
                "capacity": 8,
            },
        },
    }


class SupplyComparison(unittest.TestCase):
    def setUp(self):
        self.control = report()
        self.early = deepcopy(self.control)
        self.early.update(forecast_supply=True, completed=88, end_tick=88)
        cycle = self.early["second_cycle"]
        cycle["supply"].update(accepted=20, observed=24, completed=48)
        cycle["army"].update(accepted=48, observed=52, completed=84)
        cycle["worker_accepted"] = 52

    def test_counts_the_whole_opening_and_each_batch(self):
        saved = compare(self.control, self.early)["loops_saved"]
        self.assertEqual(saved["checkpoint"], 0)
        self.assertEqual(saved["army_complete"], 36)
        self.assertEqual(saved["opening_complete"], 32)
        self.early["second_cycle"]["started"] = 48
        self.assertEqual(
            compare(self.control, self.early)["loops_saved"]["checkpoint"], -4
        )

    def test_keeps_absent_supply_timing_unknown(self):
        for trial in (self.control, self.early):
            trial["second_cycle"]["supply"] = None
        self.assertIsNone(
            compare(self.control, self.early)["loops_saved"]["supply_ready"]
        )

    def test_rejects_mismatched_inputs_and_unconfirmed_orders(self):
        for key in (
            "seed",
            "forecast_supply",
            "completed",
            "worker_orders",
            "first_army",
            "binary_sha256",
        ):
            with self.subTest(field=key), self.assertRaises(ValueError):
                compare(self.control, dict(self.early, **{key: None}))
        for key in ("supply", "army"):
            bad = deepcopy(self.early)
            bad["second_cycle"][key]["completed"] = 4
            with self.subTest(field=key), self.assertRaises(ValueError):
                compare(self.control, bad)
