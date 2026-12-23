import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from native_opening import run_opening
from raid_comparison import compare


def report(policy):
    return {
        "policy": policy,
        "status": "verified",
        "requested": "Random",
        "race": "Protoss",
        "seed": 789,
        "caps": [540, 260, 900],
        "binary_sha256": "abc",
        "completed": 2400,
        "end_tick": 2848,
        "recover_workers": True,
        "first_army": {"kind": 73},
        "first_production": {"kind": 62},
        "spawning_pool": None,
        "raid_spec": [49, 1],
        "raid_contact": {"tick": 2404, "minerals": 30},
        "raid_initial": {"tick": 2400, "minerals": 25},
        "raid": {
            "center": [24, 36],
            "started_tick": 2400,
            "workers_at_start": [2],
            "guards_completed": [7],
            "requested_raiders": 1,
            "raiders_seen": [10],
            "worker_deaths": {},
            "guard_deaths": {},
            "known_raider_kills": {},
            "commands": 0,
            "orders": [],
            "first_contact": 2404,
            "first_guard_shot": None,
        },
        "mining_disruption": {
            "start_tick": 2400,
            "end_tick": 2848,
            "initial_workers": 1,
            "worker_loops": {
                "idle": 0,
                "gathering": 448,
                "missing": 0,
                "confirmed_dead": 0,
            },
            "net_mineral_bank_change": 5,
            "collected_minerals_delta": None,
        },
    }


class RaidComparison(unittest.TestCase):
    def test_absent_income_or_shot_is_unknown_and_deaths_use_tags(self):
        before, after = report("passive"), report("defend")
        before["raid"]["worker_deaths"] = {"2": 2848}
        after["raid"]["known_raider_kills"] = {"10": 2500}
        after["raid"]["first_guard_shot"] = 2424
        after["mining_disruption"]["collected_minerals_delta"] = 50
        delta = compare(before, after)["defend_minus_passive"]
        self.assertEqual(delta["workers_lost"], -1)
        self.assertEqual(delta["raiders_confirmed_dead"], 1)
        self.assertIsNone(delta["loops_to_first_shot"])
        self.assertIsNone(delta["collected_minerals"])

    def test_refuse_different_starts_missing_raiders_or_partial_observations(self):
        for key, field, value in (
            ("raid_contact", "minerals", 50),
            ("raid_initial", "minerals", 30),
            ("raid", "raiders_seen", []),
            ("raid", "worker_deaths", {"22": 2500}),
            ("raid", "first_contact", None),
            ("mining_disruption", "end_tick", 2844),
            ("mining_disruption", "initial_workers", 2),
        ):
            after = report("defend")
            after[key][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                compare(report("passive"), after)

    def test_raid_requires_a_real_opening_and_its_own_horizon(self):
        args = (Path(sys.executable), Path(__file__), "Terran", 456, [60, 30, 40], 90)
        with patch(
            "native_opening.subprocess.run", return_value=SimpleNamespace(stdout="{}")
        ) as run:
            run_opening(*args, raid=[105, 2], policy="passive", recover_workers=True)
            command = run.call_args.args[0]
            self.assertIn("--first-army", command)
            self.assertEqual(
                command[-5:], ["--raid", "105", "2", "--policy", "passive"]
            )
            for options in (
                {"observe_until": 400},
                {"fronts": 1},
                {"policy": "withdraw"},
            ):
                with self.assertRaises(ValueError):
                    run_opening(*args, raid=[49, 1], **options)
            for spec in ([49, 6], [0, 1], [-1, 1], [49]):
                with self.assertRaises(ValueError):
                    run_opening(*args, raid=spec)
            self.assertEqual(run.call_count, 1)
