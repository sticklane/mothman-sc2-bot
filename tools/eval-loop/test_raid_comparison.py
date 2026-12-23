import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import patch

from native_opening import MAP, main, resolve_map, run_opening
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
            **(
                {"support_commands": 0, "support_orders": []}
                if policy == "assist"
                else {}
            ),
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


def extended(policy):
    result = report(policy)
    result["first_supply"] = {"accepted": 600, "observed": 640, "completed": 1000}
    result["end_tick"] = 3744
    result["mining_disruption"].update(end_tick=3744)
    result["mining_disruption"]["worker_loops"]["gathering"] = 1344
    result["raid"].update(
        workers_completed=[2],
        guards_at_start=[7],
        workers_visible_at_end=1,
        guards_visible_at_end=1,
    )
    result["raid_production"] = {
        "target_workers": 2,
        "target_guards": 1,
        "worker_orders": 0,
        "worker_tags": [],
        "army": {
            "kind": 73,
            "count": 1,
            "completed_tags": [],
            "accepted": None,
            "completed": None,
        },
    }
    return result


def deficit_pair():
    control, treatment = extended("defend"), extended("defend")
    for arm in (control, treatment):
        arm.update(
            race="Zerg",
            requested="Zerg",
            model_sha256={"neural": "a" * 64, "owm": "b" * 64},
            shadow_scope={"guard_minimum": "one mineral line of live Drones"},
        )
        arm["first_army"]["kind"] = 105
        arm["raid_production"]["target_guards"] = 2
        arm["raid_production"]["army"].update(
            kind=105,
            count=2,
            minerals=50,
            supply_halves=2,
            producer=70,
            accepted=2412,
            observed=2416,
            completed=2796,
            completed_tags=[11, 12],
        )
        arm["raid"]["guards_completed"] = [7, 11, 12]
        arm["raid"]["samples"] = [[2400, [], [], []], [2404, [], [], []]]
        arm["shadow"] = [{"tick": 2412, "purchase": "army", "accepted_producers": [70]}]
    extra = dict(treatment["raid_production"]["army"])
    extra.update(
        producer=71,
        accepted=2800,
        observed=2804,
        completed=3184,
        completed_tags=[13, 14],
    )
    pending = dict(
        extra,
        producer=72,
        accepted=3200,
        observed=3204,
        completed=None,
        completed_tags=[],
    )
    treatment["deficit_reinforcements"] = [extra, pending]
    treatment["raid"]["guards_completed"].extend([13, 14])
    treatment["raid"]["samples"].append([3184, [[13], [14]], [], []])
    for tick, producer in ((2800, 71), (3200, 72)):
        treatment["shadow"].append(
            {
                "tick": tick,
                "guard_candidate": True,
                "requested_guard": True,
                "observed_workers": 16,
                "purchase": "army",
                "accepted_producers": [producer],
                "open_producers": [producer],
                "unrestricted": [producer],
                "larva": {
                    "early_survival_deficit": True,
                    "proposal": [],
                    "ally_supply": 1.0,
                    "safe_supply": 2.0,
                },
            }
        )
    return control, treatment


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

    def test_assist_comparisons_keep_guard_and_support_orders_separate(self):
        assist = report("assist")
        assist["raid"].update(
            commands=1,
            orders=[{"loop": 2404}],
            support_commands=3,
            support_orders=[
                [2404, 23, [2], 10, False],
                [2408, 3666, [2], 111, False],
                [2412, 23, [2], 10, False],
            ],
        )
        for baseline in ("defend", "passive"):
            result = compare(report(baseline), assist)
            self.assertEqual(result["assist"]["combat_commands"], 1)
            self.assertEqual(result[f"assist_minus_{baseline}"]["support_commands"], 3)
        with self.assertRaises(ValueError):
            compare(assist, report("defend"))
        malformed = report("passive")
        malformed["raid"]["support_commands"] = 1
        with self.assertRaises(ValueError):
            compare(malformed, assist)

    def test_map_metadata_must_match_if_present(self):
        before, after = report("passive"), report("defend")
        self.assertIn("defend_minus_passive", compare(before, after))
        after.update(map="Local.SC2Map", map_sha256="a" * 64)
        with self.assertRaisesRegex(ValueError, "map identity"):
            compare(before, after)
        before.update(map="Local.SC2Map", map_sha256="a" * 64)
        self.assertEqual(compare(before, after)["map"], "Local.SC2Map")
        for key, value in (("map", "Elsewhere.SC2Map"), ("map_sha256", "b" * 64)):
            with (
                self.subTest(key=key),
                self.assertRaisesRegex(ValueError, "map identity"),
            ):
                compare(before, {**after, key: value})

    def test_map_resolution_and_assist_launch(self):
        with TemporaryDirectory() as root:
            arena = Path(root)
            maps = arena / "maps"
            maps.mkdir()
            custom = maps / "Another Map.SC2Map"
            custom.write_bytes(b"custom map")
            (maps / "Outside.SC2Map").symlink_to(arena / "Outside.SC2Map")
            for name in (
                "/abs.SC2Map",
                "../escape.SC2Map",
                "dir/bad.SC2Map",
                r"dir\bad.SC2Map",
                "mount:bad.SC2Map",
                "bad.txt",
                "Outside.SC2Map",
            ):
                with self.subTest(name=name), self.assertRaises(ValueError):
                    resolve_map(arena, name)
            self.assertEqual(resolve_map(arena, MAP), maps / MAP)
            args = (
                Path(sys.executable),
                resolve_map(arena, custom.name),
                "Terran",
                456,
                [60, 30, 40],
                90,
            )
            with patch(
                "native_opening.subprocess.run",
                return_value=SimpleNamespace(stdout="{}"),
            ) as run:
                result = run_opening(*args, raid=[49, 1], policy="assist")
                self.assertEqual(result["map"], custom.name)
                self.assertEqual(len(result["map_sha256"]), 64)
                command = run.call_args.args[0]
                self.assertTrue(
                    any(
                        part.startswith(f"{custom}:") and part.endswith(":ro")
                        for part in command
                    )
                )
                self.assertEqual(command[-2:], ["--policy", "assist"])
                with self.assertRaisesRegex(ValueError, "requires --raid"):
                    run_opening(*args, fronts=1, policy="assist")

    def test_cli_custom_map_and_assist_policy_reach_runner(self):
        with TemporaryDirectory() as root:
            arena = Path(root)
            argv = [
                "native_opening",
                sys.executable,
                "--seed",
                "456",
                "--race",
                "Terran",
                "--caps",
                "60",
                "30",
                "40",
                "--arena-dir",
                root,
                "--map",
                "Example.SC2Map",
                "--raid",
                "49",
                "1",
                "--policy",
                "assist",
            ]
            with (
                patch.object(sys, "argv", argv),
                patch("native_opening.run_opening", return_value={}) as runner,
                patch("builtins.print"),
            ):
                main()
            self.assertEqual(
                runner.call_args.args[1], arena / "maps" / "Example.SC2Map"
            )
            self.assertEqual(runner.call_args.args[9], "assist")
            self.assertEqual(runner.call_args.kwargs["raid"], [49, 1])

    def test_approach_requires_raid_and_forwards_flag(self):
        args = (Path(sys.executable), Path(__file__), "Terran", 456, [60, 30, 40], 90)
        with patch(
            "native_opening.subprocess.run", return_value=SimpleNamespace(stdout="{}")
        ) as run:
            with self.assertRaisesRegex(ValueError, "approach requires --raid"):
                run_opening(*args, approach=True)
            run.assert_not_called()
            run_opening(*args, raid=[49, 1], approach=True)
            self.assertEqual(
                run.call_args.args[0][-4:], ["--raid", "49", "1", "--approach"]
            )

    def test_approach_pairs_require_positive_finite_clearance(self):
        before, after = report("passive"), report("assist")
        self.assertIs(compare(before, after)["approach"], False)
        before["approach"] = True
        with self.assertRaisesRegex(ValueError, "unmatched approach"):
            compare(before, after)
        after["approach"] = True
        before["raid"]["minimum_worker_clearance"] = 2.0
        for invalid in (None, 0, -1, True, "3", float("nan"), float("inf")):
            after["raid"]["minimum_worker_clearance"] = invalid
            with (
                self.subTest(clearance=invalid),
                self.assertRaisesRegex(ValueError, "clearance"),
            ):
                compare(before, after)
        after["raid"]["minimum_worker_clearance"] = 2.0
        self.assertIs(compare(before, after)["approach"], True)

    def test_support_trace_rejects_unverified_orders(self):
        bad_orders = [
            None,
            {"tick": 2404},
            [2404],
            [2401, 23, [2], 10, False],
            [2848, 23, [2], 10, False],
            [2404, 1, [2], 10, False],
            [2404, 23, [7], 10, False],
            [2404, 23, [2, 2], 10, False],
            [2404, 23, [], 10, False],
            [2404, 23, [2], 99, False],
            [2404, 3666, [2], 10, False],
            [2404, 23, [2], 10, True],
        ]
        for order in bad_orders:
            with (
                self.subTest(order=order),
                self.assertRaisesRegex(ValueError, "support"),
            ):
                after = report("assist")
                after["raid"].update(support_commands=1, support_orders=[order])
                compare(report("defend"), after)
        after = report("assist")
        del after["raid"]["support_orders"]
        with self.assertRaisesRegex(ValueError, "support"):
            compare(report("defend"), after)

    def test_start_and_contact_placement_samples_must_match(self):
        from copy import deepcopy

        before = report("defend")
        before["raid"]["samples"] = [
            [2400, [[7, 24.0, 36.0]], [], [[2, 23.5, 37.0]]],
            [2404, [[7, 24.0, 36.0]], [[10, 24.0, 38.0]], [[2, 23.5, 37.0]]],
        ]
        after = deepcopy(before)
        after["policy"] = "assist"
        after["raid"].update(support_commands=0, support_orders=[])
        compare(before, after)
        for frame, column in ((0, 1), (0, 3), (1, 1), (1, 2), (1, 3)):
            modified = deepcopy(after)
            modified["raid"]["samples"][frame][column][0][1] += 0.5
            with (
                self.subTest(frame=frame, column=column),
                self.assertRaisesRegex(ValueError, "initial raid samples"),
            ):
                compare(before, modified)
        del after["raid"]["samples"]
        with self.assertRaisesRegex(ValueError, "initial raid samples"):
            compare(before, after)

    def test_extended_raids_pair_actual_outcomes_even_if_production_fails(self):
        before, after = extended("defend"), extended("assist")
        after["raid_production"].update(
            worker_tags=[3, 4],
            worker_orders=2,
            worker_receipts=[[2500, 1], [3104, 1]],
            worker_deaths=1,
        )
        after["raid_production"]["army"].update(
            completed_tags=[8], accepted=2500, completed=2900
        )
        after["raid"].update(
            workers_completed=[2, 3, 4],
            guards_completed=[7, 8],
            support_commands=1,
            support_orders=[[3000, 23, [3], 10, False]],
            worker_deaths={"2": 3100},
            guard_deaths={"8": 3200},
            workers_visible_at_end=2,
            guards_visible_at_end=1,
        )
        result = compare(before, after)
        self.assertEqual(result["defend"]["production_completed"], 0)
        self.assertEqual(result["assist"]["production_completed"], 1)
        self.assertEqual(result["assist"]["new_guards_completed"], 1)
        self.assertEqual(result["assist"]["guards_remaining"], 1)
        self.assertEqual(result["assist_minus_defend"]["post_raid_worker_orders"], 2)
        self.assertEqual(result["assist_minus_defend"]["workers_lost"], 1)

        after["raid_production"]["worker_receipts"].pop()
        with self.assertRaisesRegex(ValueError, "worker receipts"):
            compare(before, after)
        self.assertEqual(result["assist"]["initial_workers_lost"], 1)
        self.assertEqual(result["assist"]["reinforcements_lost"], 1)
        self.assertEqual(result["assist"]["loops_to_reinforcement"], 500)
        self.assertEqual(result["assist"]["loops_to_army_order_accepted"], 100)
        self.assertIsNone(result["defend"]["loops_to_army_order_accepted"])
        self.assertEqual(result["defend"]["worker_shortfall"], 1)
        after["raid_production"]["worker_receipts"].append([2504, 1])
        with self.assertRaisesRegex(ValueError, "before confirmed losses"):
            compare(before, after)
        after["raid_production"]["worker_receipts"][-1][0] = 3104
        after["raid_production"]["target_workers"] = 3
        with self.assertRaisesRegex(ValueError, "production targets"):
            compare(before, after)
        with self.assertRaisesRegex(ValueError, "production targets"):
            compare(report("defend"), after)

    def test_deficit_comparison_pairs_serial_batches_separately_from_tactics(self):
        control, treatment = deficit_pair()
        result = compare(control, treatment)
        self.assertEqual(result["tactics_policy"], "defend")
        self.assertEqual(result["shadow"]["deficit_army_orders"], 0)
        self.assertEqual(result["respond_to_deficit"]["deficit_army_orders"], 2)
        self.assertEqual(result["respond_to_deficit"]["deficit_batches_completed"], 1)
        self.assertEqual(result["respond_to_deficit"]["new_guards_completed"], 4)
        self.assertEqual(result["respond_to_deficit"]["deficit_guards_completed"], 2)
        self.assertEqual(
            result["respond_to_deficit_minus_shadow"]["new_guards_completed"], 2
        )

        control, treatment = deficit_pair()
        treatment["deficit_reinforcements"] = []
        treatment["shadow"] = control["shadow"]
        treatment["raid"]["guards_completed"] = control["raid"]["guards_completed"]
        result = compare(control, treatment)
        self.assertEqual(result["respond_to_deficit"]["deficit_army_orders"], 0)

    def test_deficit_comparison_rejects_unmatched_or_unverified_evidence(self):
        corruptions = (
            (lambda r: r.update(policy="assist"), "same-policy"),
            (
                lambda r: r["model_sha256"].update(neural="c" * 64),
                "unmatched shadow models",
            ),
            (lambda r: r["raid_initial"].update(minerals=30), "unmatched raid_initial"),
            (
                lambda r: r["deficit_reinforcements"][1].update(accepted=3180),
                "nonchronological",
            ),
            (
                lambda r: r["deficit_reinforcements"][0].update(
                    completed_tags=[11, 13]
                ),
                "reused tags",
            ),
            (
                lambda r: r["deficit_reinforcements"][0].update(completed=3188),
                "nonchronological",
            ),
            (
                lambda r: r["raid"]["guards_completed"].remove(13),
                "completed unit rosters",
            ),
            (
                lambda r: r["shadow"][1].update(observed_workers=15),
                "reinforcement approval",
            ),
            (
                lambda r: r["shadow"][1].update(requested_guard=False),
                "reinforcement approval",
            ),
            (
                lambda r: r["shadow"][1].update(guard_candidate=False),
                "reinforcement approval",
            ),
            (
                lambda r: r["shadow"][1].update(accepted_producers=[79]),
                "reinforcement approval",
            ),
            (
                lambda r: r["shadow"].append(
                    {"tick": 3400, "purchase": "army", "accepted_producers": [90]}
                ),
                "shadow army receipts",
            ),
        )
        for mutate, reason in corruptions:
            with (
                self.subTest(reason=reason),
                self.assertRaisesRegex(ValueError, reason),
            ):
                control, treatment = deficit_pair()
                mutate(treatment)
                compare(control, treatment)

    def test_forecast_modes_and_initial_supply_must_match(self):
        before, after = extended("defend"), extended("assist")
        after["forecast_supply"] = False
        self.assertIs(compare(before, after)["forecast_supply"], False)
        after["forecast_supply"] = 0
        with self.assertRaisesRegex(ValueError, "invalid forecast_supply"):
            compare(before, after)
        after["forecast_supply"] = True
        with self.assertRaisesRegex(ValueError, "unmatched forecast_supply"):
            compare(before, after)
        before["forecast_supply"] = True
        self.assertIs(compare(before, after)["forecast_supply"], True)
        after["first_supply"]["completed"] += 4
        with self.assertRaisesRegex(ValueError, "unmatched first_supply"):
            compare(before, after)

    def test_forecast_supply_can_complete_before_raid_but_must_be_chronological(self):
        before, after = extended("defend"), extended("assist")
        supply = {"accepted": 2200, "observed": 2300, "completed": 2396}
        after["raid_production"]["supply"] = supply
        with self.assertRaisesRegex(ValueError, "supply timeline"):
            compare(before, after)
        before["forecast_supply"] = after["forecast_supply"] = True
        self.assertEqual(
            compare(before, after)["assist"]["supply_production_completed"], 1
        )
        for stage, invalid in (
            ("accepted", -4),
            ("accepted", 2304),
            ("accepted", None),
            ("observed", -4),
            ("observed", 2400),
            ("observed", None),
            ("completed", -4),
            ("completed", 3748),
        ):
            with (
                self.subTest(stage=stage, invalid=invalid),
                self.assertRaisesRegex(ValueError, "supply timeline"),
            ):
                after["raid_production"]["supply"] = {**supply, stage: invalid}
                compare(before, after)
