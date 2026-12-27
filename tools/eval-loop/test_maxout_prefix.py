import json
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch

from maxout_prefix import compare, outcome, policy_args, reuse_baseline, sha256, verify

CASE = {
    "id": "P-v-T",
    "race": "Protoss",
    "opponent": "Terran",
    "policy": {"gas": True, "expand": True, "support_tech": True},
}


def receipt(tick, ability=1006, *, result=1):
    return {
        "tick": tick,
        "ability": ability,
        "queue": False,
        "actors": [42],
        "result": result,
        "target": None,
    }


def host(end=16, contact=None):
    stop = end + 4 if contact is None else contact
    orders = [receipt(0), receipt(4)]
    return {
        "requested": "Protoss",
        "race": "Protoss",
        "opponent_requested": "Terran",
        "difficulty": 1,
        "seed": 789,
        "loop_limit": 16,
        "caps": [540, 260, 900],
        "maxout": True,
        "gas": True,
        "expand": True,
        "support_tech": {"started": 0},
        "result": "Limit" if contact is None else "Contact",
        "end_tick": end,
        "stats": {"first_contact": contact, "workers_ordered": 2},
        "checkpoints": [
            {
                "tick": tick,
                "used": 15,
                "cap": 15,
                "enemy": 0,
                "minerals": 50,
                "workers": 12,
                "worker_orders": min(tick // 4, 2),
            }
            for tick in range(0, stop, 4)
        ],
        "purchases": orders,
        "unit_commands": orders,
    }


class PrefixTests(TestCase):
    def test_sighting_uses_one_clock_and_requires_both_observations(self):
        left, right = host(end=240), host(end=240)
        self.assertIsNone(compare(left, right, matching_start=True)["sighting_window"])
        for side, first in ((left, 12), (right, 4)):
            side["stats"]["first_contact"] = first
            for f in side["checkpoints"]:
                f.update(enemy=int(f["tick"] >= first), army=int(f["tick"] >= 12))

        def window():
            return compare(left, right, matching_start=True)["sighting_window"]

        first = window()["first"]
        self.assertEqual(first["tick"], 4)
        self.assertEqual(first["baseline"]["enemy"], 0)
        self.assertEqual(first["baseline"]["army"], 0)
        self.assertEqual(first["candidate"]["enemy"], 1)
        self.assertEqual(window()["ten_seconds_later"]["tick"], 228)
        right["checkpoints"] = right["checkpoints"][:57]
        right["end_tick"] = 224
        self.assertIsNone(window()["ten_seconds_later"])
        right.update(result="Contact", checkpoints=right["checkpoints"][:1], end_tick=4)
        self.assertIsNone(window())

    def test_fixed_window_keeps_first_max_and_measures_gross_income(self):
        run = dict(host(), through_contact=True, through_limit=True)
        for frame in run["checkpoints"]:
            frame.update(
                used=200 if frame["tick"] == 8 else 198, cap=200,
                workers_committed=60, workers_wanted=60, army=50,
                worker_slots=1, army_ready=False, idle_producers=0,
            )
        rows = [[t, 12, 0, 10, 0, 100 + t, 32 + t] for t in range(0, 17, 4)]
        run["harvest"] = {"samples": rows}
        verify(run, CASE, 789, 16, through_contact=True, through_limit=True)
        measured = outcome(run)
        self.assertEqual(measured["opening"]["cutoff_tick"], 0)
        self.assertIsNone(measured["opening"]["play_book"])
        self.assertEqual(measured["opening"]["reference_book"], "PvT-19-NEXUS-BLINK-COLOSSUS")
        self.assertNotIn("opening", outcome(dict(run, rush_goal=True)))
        self.assertEqual(measured["supply_ticks"]["199"], 8)
        self.assertEqual(measured["supply_ticks"]["200"], 8)
        for frame in run["checkpoints"]:
            frame.update(workers=56, hidden_workers=3, worker_jobs=76)
        workers = outcome(run)["workforce"]
        self.assertEqual(workers["199"], {
            "tick": 8, "used": 200, "active": 59, "committed": 63,
            "jobs": 79, "target": 63, "other_supply": 141,
        })
        self.assertEqual(workers["200"], workers["199"])
        del run["checkpoints"][2]["hidden_workers"]
        self.assertIsNone(outcome(run)["workforce"]["199"])
        self.assertEqual(measured["end_supply"], 198)
        self.assertEqual(measured["collected"], {"minerals": 16, "gas": 16})
        rows[2][5] = 0
        rows[2][6] = None
        self.assertEqual(outcome(run)["collected"], {"minerals": None, "gas": None})
        rows.pop()
        with self.assertRaisesRegex(ValueError, "harvest"):
            outcome(run)

    def test_fixed_window_refuses_a_truncated_or_different_control(self):
        settings = {"through_contact": True, "through_limit": True}
        for run in (
            dict(host(), through_contact=True),
            dict(host(), **settings, result="Maxed"),
            dict(host(end=12), **settings),
        ):
            with self.assertRaises(ValueError):
                verify(run, CASE, 789, 16, **settings)
        with self.assertRaisesRegex(ValueError, "settings"):
            verify(dict(host(), **settings), CASE, 789, 16, through_contact=True)

    def test_whole_run_separates_the_opening_and_each_later_block(self):
        run = host()
        run["purchases"] = [receipt(0), receipt(4, 881)]
        for frame, cap in zip(run["checkpoints"], (15, 15, 23, 31, 31), strict=True):
            frame.update(
                used=cap, cap=cap, workers_committed=14, workers_wanted=16,
                worker_slots=1, army_ready=False, idle_producers=0, army=0,
            )
        measured = outcome(run)
        self.assertEqual(measured["first_supply"]["delivery_tick"], 8)
        self.assertEqual(measured["capped_loops_by_limit"], {"15": 8, "23": 4, "31": 4})
        self.assertEqual(measured["readiness"]["opening_cap_loops"], 8)
        self.assertEqual(measured["readiness"]["later_cap_ready_loops"], 8)
        self.assertIsNone(measured["supply_ticks"]["200"])
        self.assertEqual(measured["end_supply"], 31)
        self.assertEqual(measured["minutes"], {})

    def test_full_supply_counts_as_a_finish_without_adding_blocked_time(self):
        run = host(end=1344)
        run["result"] = "Maxed"
        for frame in run["checkpoints"]:
            frame.update(
                used=199, cap=200, workers_committed=70, workers_wanted=70,
                worker_slots=0, army_ready=False, idle_producers=0, army=40,
            )
        run["checkpoints"][-1]["used"] = 200
        measured = outcome(run)
        self.assertEqual(measured["supply_ticks"]["200"], 1344)
        self.assertEqual(measured["minutes"]["1"]["army"], 40)
        self.assertEqual(measured["capped_loops_by_limit"], {})

    def test_reuse_checks_inputs_before_publishing_the_control(self):
        with TemporaryDirectory() as root, patch(
            "maxout_prefix.start_position", return_value=(33, 138)
        ):
            path = Path(root) / "baseline.json"
            replay = path.with_suffix(".SC2Replay")
            replay.write_bytes(b"MPQ replay")
            output = Path(root) / "copied.SC2Replay"
            row = {
                "host": host(), "binary_sha256": "build", "map_sha256": "map", "start": [33, 138],
                "replay_path": str(replay), "replay_sha256": sha256(replay),
            }

            def reuse(**updates):
                path.write_text(json.dumps(dict(row, **updates)))
                return reuse_baseline(
                    path, output, CASE, 789, 16, ("build", "map"), through_contact=False
                )

            with self.assertRaisesRegex(ValueError, "book trial"):
                reuse(host=dict(host(), play_book="PvT-19-NEXUS-BLINK-COLOSSUS"))
            self.assertFalse(output.exists())
            for change in (
                {"binary_sha256": "other"}, {"map_sha256": "other"},
                {"host": dict(host(), seed=12)}, {"start": [138, 33]},
                {"replay_path": "other"}, {"replay_sha256": "other"},
                {"host": dict(host(), through_contact=True)},
            ):
                with self.subTest(change=change), self.assertRaises(ValueError):
                    reuse(**change)
                self.assertFalse(output.exists())
            result = reuse()
            self.assertEqual(result, dict(row, start=(33, 138), replay_path=str(output)))
            self.assertEqual(sha256(output), row["replay_sha256"])

    def test_computer_flags_follow_parser_order_for_each_opening(self):
        common = {"expand": True, "gas": True, "support_tech": True}
        for opening, departure, expected in (
            ({}, True, ["--gas", "--expand", "--support-tech", "--wait-for-support"]),
            (
                {"rush_goal": True},
                True,
                [
                    "--gas",
                    "--expand",
                    "--rush-goal",
                    "--support-tech",
                    "--wait-for-support",
                ],
            ),
            (
                {"twelve_pool": True},
                False,
                ["--gas", "--expand", "--twelve-pool", "--support-tech"],
            ),
        ):
            policy = dict(
                sorted((common | opening | {"wait_for_support": departure}).items())
            )
            self.assertEqual(policy_args(policy), expected)

    def test_missing_contact_counter_is_valid_only_for_normal_finish(self):
        report = host()
        del report["stats"]["first_contact"]
        verify(report, CASE, 789, 16)
        with self.assertRaisesRegex(ValueError, "terminal"):
            verify(report | {"result": "Contact"}, CASE, 789, 16)

    def test_contact_truncates_both_arms_and_counts_precontact_workers(self):
        baseline, candidate = host(8, 8), host()
        candidate["checkpoints"][2]["minerals"] = 0
        candidate["purchases"].append(receipt(8))
        verify(baseline, CASE, 789, 16)
        verify(candidate, CASE, 789, 16)

        report = compare(baseline, candidate, matching_start=True)
        self.assertEqual(report["cutoff_reason"], "first_contact")
        self.assertEqual(report["cutoff"], 8)
        self.assertEqual(report["first_contacts"], {"baseline": 8, "candidate": None})
        self.assertIsNone(report["first_state_difference"])
        self.assertIsNone(report["first_receipt_difference"])
        self.assertIsNone(report["purchase_window"])
        self.assertEqual(report["last_common_state"]["tick"], 4)
        for side in report["sides"].values():
            self.assertEqual(side["accepted_workers"], 2)
            self.assertEqual(side["capped_loops"], 8)

    def test_purchase_window_retains_each_producer_and_stops_at_shared_cutoff(self):
        baseline, candidate = host(12, 12), host()
        candidate["purchases"][1] = dict(receipt(4), actors=[42, 43])
        candidate["purchases"].extend(
            [receipt(8, 881, result=2), receipt(8), receipt(12, 881)]
        )
        window = compare(baseline, candidate, matching_start=True)["purchase_window"]
        self.assertEqual(window, {
            "start": 4,
            "stop_exclusive": 12,
            "baseline": {"NEXUSTRAIN_PROBE": {"42": [4]}},
            "candidate": {"NEXUSTRAIN_PROBE": {"42": [4, 8], "43": [4]}},
        })

    def test_expansion_compares_spending_before_the_earlier_order_even_beyond_model_window(self):
        baseline, candidate = host(720), host(720)
        baseline["purchases"].extend([receipt(8, 880, result=2), receipt(700, 880)])
        candidate["purchases"].extend([
            dict(receipt(8), actors=[42, 43]), receipt(700, 881), receipt(708, 880)
        ])
        for run in (baseline, candidate):
            run["mineral_ledger"] = [[t, 50, 0] for t in range(0, 720, 4)]
        candidate["mineral_ledger"][2] = [8, 10, 5]
        candidate["checkpoints"][175]["minerals"] = 350
        baseline["checkpoints"][175]["minerals"] = 400
        result = compare(baseline, candidate, matching_start=True)["expansion_window"]
        self.assertEqual(result["decision_tick"], 700)
        self.assertEqual(result["delay_loops"], 8)
        self.assertEqual(result["candidate"], {
            "order": 708, "minerals": 350, "spent": 40, "starts": {"NEXUSTRAIN_PROBE": 2}
        })
        self.assertEqual(result["baseline"], {
            "order": 700, "minerals": 400, "spent": 0, "starts": {}
        })
        candidate["mineral_ledger"][3][0] = 16
        with self.assertRaisesRegex(ValueError, "mineral ledger"):
            compare(baseline, candidate, matching_start=True)

    def test_unobserved_expansion_is_censored_at_contact(self):
        left, right = host(12, 12), host()
        left["purchases"].append(receipt(8, 880))
        right["purchases"].append(receipt(12, 880))
        result = compare(left, right, matching_start=True)["expansion_window"]
        self.assertEqual(result["decision_tick"], 8)
        self.assertEqual(result["baseline"]["order"], 8)
        self.assertIsNone(result["candidate"]["order"])
        self.assertNotIn("delay_loops", result)
        self.assertNotIn("spent", result["candidate"])

    def test_purchase_window_is_limited_to_one_model_interval(self):
        baseline, candidate = host(700), host(700)
        candidate["purchases"].extend([receipt(8, 881), receipt(676), receipt(680)])
        window = compare(baseline, candidate, matching_start=True)["purchase_window"]
        self.assertEqual(window["stop_exclusive"], 680)
        self.assertEqual(window["candidate"]["NEXUSTRAIN_PROBE"], {"42": [676]})
        self.assertEqual(window["baseline"], {})

    def test_receipt_evidence_requires_state_match_through_decision(self):
        baseline, candidate = host(), host()
        candidate["purchases"][1] = receipt(4, 880, result=2)
        candidate["checkpoints"][2]["minerals"] = 0

        report = compare(baseline, candidate, matching_start=True)
        self.assertTrue(report["policy_evidence"])
        self.assertEqual(
            report["first_receipt_difference"]["candidate"], receipt(4, 880, result=2)
        )
        self.assertEqual(
            report["first_state_difference"],
            {"tick": 8, "fields": {"minerals": [50, 0]}},
        )
        self.assertFalse(
            compare(baseline, candidate, matching_start=False)["policy_evidence"]
        )

        candidate["checkpoints"][1]["used"] = 12
        report = compare(baseline, candidate, matching_start=True)
        self.assertFalse(report["policy_evidence"])
        self.assertEqual(report["last_common_state"]["tick"], 0)

    def test_result_only_difference_is_not_evidence_of_a_policy_change(self):
        baseline, candidate = host(), host()
        candidate["purchases"][1]["result"] = 2
        report = compare(baseline, candidate, matching_start=True)
        self.assertFalse(report["policy_evidence"])
        self.assertEqual(report["first_receipt_difference"]["candidate"]["result"], 2)

    def test_planner_outputs_are_logged_separately_from_recorded_state(self):
        baseline, candidate = host(), host()
        for frame in baseline["checkpoints"][1:4]:
            frame["expansion_action"] = "Wait"
            frame["workers_wanted"] = 16
        for frame in candidate["checkpoints"][1:4]:
            frame["expansion_action"] = "Save"
            frame["workers_wanted"] = 17
        candidate["unit_commands"] = [*candidate["unit_commands"], receipt(12, 16)]
        candidate["checkpoints"][4]["minerals"] = 100

        report = compare(baseline, candidate, matching_start=True)
        self.assertEqual(report["first_policy_difference"], {
            "tick": 4,
            "fields": {"expansion_action": ["Wait", "Save"], "workers_wanted": [16, 17]},
        })
        self.assertEqual(report["first_state_difference"], {
            "tick": 16, "fields": {"minerals": [50, 100]},
        })
        self.assertEqual(report["last_common_state"]["tick"], 12)
        self.assertEqual(report["first_command_difference"]["tick"], 12)
        self.assertTrue(report["policy_evidence"])
        self.assertFalse(
            compare(baseline, candidate, matching_start=False)["policy_evidence"]
        )

    def test_worker_jobs_are_optional_policy_evidence(self):
        baseline, candidate = host(), host()
        for frame in candidate["checkpoints"]:
            frame["worker_jobs"] = 95
        candidate["checkpoints"][3]["workers_wanted"] = 88
        report = compare(baseline, candidate, matching_start=True)
        self.assertIsNone(report["first_state_difference"])
        self.assertEqual(report["first_policy_difference"]["tick"], 12)
        baseline["checkpoints"][1]["worker_jobs"] = 89
        report = compare(baseline, candidate, matching_start=True)
        self.assertIsNone(report["first_state_difference"])
        self.assertEqual(report["first_policy_difference"], {
            "tick": 4, "fields": {"worker_jobs": [89, 95]},
        })

    def test_capacity_diagnostic_can_change_with_the_first_command(self):
        baseline, candidate = host(), host()
        baseline["checkpoints"][3]["capacity"] = "site_found"
        candidate["checkpoints"][3]["capacity"] = "other_priority"
        candidate["unit_commands"] = [*candidate["unit_commands"], receipt(12, 16)]

        report = compare(baseline, candidate, matching_start=True)
        self.assertEqual(report["first_command_difference"]["tick"], 12)
        self.assertEqual(report["first_policy_difference"], {
            "tick": 12, "fields": {"capacity": ["site_found", "other_priority"]},
        })
        self.assertIsNone(report["first_state_difference"])
        self.assertTrue(report["policy_evidence"])

        candidate["checkpoints"][3]["minerals"] = 100
        report = compare(baseline, candidate, matching_start=True)
        self.assertEqual(report["first_state_difference"], {
            "tick": 12, "fields": {"minerals": [50, 100]},
        })
        self.assertFalse(report["policy_evidence"])

    def test_worker_target_can_change_on_the_loop_with_a_new_worker_order(self):
        baseline, candidate = host(), host()
        baseline["checkpoints"][1].update(workers_wanted=16, workers_committed=14)
        candidate["checkpoints"][1].update(workers_wanted=17, workers_committed=14)
        # The fixture shares purchase and command lists within each arm.
        baseline["purchases"].pop(1)

        report = compare(baseline, candidate, matching_start=True)
        self.assertEqual(report["first_policy_difference"], {
            "tick": 4, "fields": {"workers_wanted": [16, 17]},
        })
        self.assertIsNone(report["first_state_difference"])
        self.assertTrue(report["policy_evidence"])

        candidate["checkpoints"][1]["workers_committed"] += 1
        report = compare(baseline, candidate, matching_start=True)
        self.assertEqual(report["first_state_difference"], {
            "tick": 4, "fields": {"workers_committed": [14, 15]},
        })
        self.assertFalse(report["policy_evidence"])

    def test_policy_difference_can_follow_the_first_state_difference(self):
        baseline, candidate = host(), host()
        candidate["checkpoints"][0]["minerals"] = 100
        candidate["checkpoints"][1]["expansion_action"] = "Save"
        report = compare(baseline, candidate, matching_start=True)
        self.assertEqual(report["first_state_difference"]["tick"], 0)
        self.assertEqual(report["first_policy_difference"], {
            "tick": 4, "fields": {"expansion_action": [None, "Save"]},
        })
        self.assertIsNone(report["last_common_state"])
        self.assertFalse(report["policy_evidence"])

    def test_shorter_normal_finish_excludes_other_arms_terminal_tick_orders(self):
        baseline, candidate = host(), host()
        baseline["end_tick"] = 8
        baseline["result"] = "Maxed"
        del baseline["checkpoints"][3:]
        for arm in (baseline, candidate):
            arm["checkpoints"][2].update(used=200, cap=200)
        candidate["purchases"].append(receipt(8))
        verify(baseline, CASE, 789, 16)
        verify(candidate, CASE, 789, 16)

        report = compare(baseline, candidate, matching_start=True)
        self.assertEqual(report["cutoff_reason"], "shorter_finish")
        self.assertIsNone(report["first_receipt_difference"])
        self.assertEqual(report["last_common_state"]["tick"], 8)
        self.assertEqual(report["sides"]["baseline"]["capped_loops"], 8)

    def test_move_at_an_earlier_tick_changes_policy_even_with_same_purchases(self):
        left, right = host(), host()
        right["unit_commands"] = [receipt(0), receipt(4), receipt(8, 16)]
        verify(right, CASE, 789, 16)
        comparison = compare(left, right, matching_start=True)
        self.assertTrue(comparison["policy_evidence"])
        self.assertEqual(
            comparison["first_command_difference"],
            {"tick": 8, "baseline": None, "candidate": receipt(8, 16)},
        )
        self.assertIsNone(comparison["first_receipt_difference"])
        self.assertEqual(
            comparison["sides"]["candidate"]["first_four_worker_orders"], [0, 4]
        )

    def test_later_command_is_not_recorded_as_a_simultaneous_purchase(self):
        left, right = host(), host()
        right["purchases"][1] = receipt(8)
        right["checkpoints"][2]["worker_orders"] = 1
        comparison = compare(left, right, matching_start=True)
        self.assertIsNone(comparison["first_receipt_difference"]["candidate"])
        self.assertEqual(
            comparison["sides"]["candidate"]["first_four_worker_orders"], [0, 8]
        )
        right["unit_commands"] = [receipt(0)]
        with self.assertRaisesRegex(ValueError, "missing from command stream"):
            verify(right, CASE, 789, 16)

    def test_verify_rejects_contact_frame_and_unmatched_policy(self):
        report = host()
        verify(report, CASE, 789, 16)
        with self.assertRaisesRegex(ValueError, "settings"):
            verify(report | {"twelve_pool": True}, CASE, 789, 16)

        report["checkpoints"][1]["enemy"] = 1
        with self.assertRaisesRegex(ValueError, "contact-free"):
            verify(report, CASE, 789, 16)

    def test_continued_comparison_includes_commands_after_contact(self):
        left, right = host(), host()
        for arm in (left, right):
            arm["through_contact"] = True
            arm["stats"]["first_contact"] = 8
            arm["checkpoints"][2]["enemy"] = 1
        right["unit_commands"] = [receipt(0), receipt(4), receipt(12, 16)]

        for arm in (left, right):
            verify(arm, CASE, 789, 16, through_contact=True)
        report = compare(left, right, matching_start=True)
        self.assertEqual(report["cutoff"], 16)
        self.assertEqual(report["cutoff_reason"], "shorter_finish")
        self.assertEqual(report["first_contacts"], {"baseline": 8, "candidate": 8})
        self.assertIsNone(report["sighting_window"]["first"]["baseline"]["army"])
        self.assertEqual(report["first_command_difference"]["tick"], 12)

    def test_income_window_stops_at_the_other_builds_finish(self):
        left, right = host(12), host(16)
        left["through_contact"] = right["through_contact"] = True
        right["unit_commands"] = right["purchases"] = [receipt(0), receipt(4, 881)]
        right["harvest"] = {
            "worker_loops": 5,
            "samples": [[t, 12, 0, 10, 0, 10 + t, 0] for t in range(0, 17, 4)],
        }
        report = compare(left, right, matching_start=True)
        sample = report["purchase_window"]["harvest"]
        self.assertIsNone(sample["baseline"])
        first, = sample["candidate"]["windows"]
        self.assertEqual(first["end_tick"], 12)
        self.assertEqual(first["minerals"]["collected"], 8)

    def test_continued_verification_requires_mode_and_matching_contact(self):
        report = host() | {"through_contact": True}
        verify(report, CASE, 789, 16, through_contact=True)
        with self.assertRaisesRegex(ValueError, "settings"):
            verify(report, CASE, 789, 16)
        for marker in (False, 1, None):
            with (
                self.subTest(marker=marker),
                self.assertRaisesRegex(ValueError, "settings"),
            ):
                verify(
                    report | {"through_contact": marker},
                    CASE,
                    789,
                    16,
                    through_contact=True,
                )
        with self.assertRaisesRegex(ValueError, "terminal"):
            verify(
                host(8, 8) | {"through_contact": True},
                CASE,
                789,
                16,
                through_contact=True,
            )

        report["checkpoints"][-1]["enemy"] = 2
        for claimed in (None, 12, 20, "16"):
            with (
                self.subTest(claimed=claimed),
                self.assertRaisesRegex(ValueError, "first contact"),
            ):
                report["stats"]["first_contact"] = claimed
                verify(report, CASE, 789, 16, through_contact=True)

        report["stats"]["first_contact"] = 16
        verify(report, CASE, 789, 16, through_contact=True)
        report["checkpoints"][-1]["enemy"] = -1
        with self.assertRaisesRegex(ValueError, "enemy count"):
            verify(report, CASE, 789, 16, through_contact=True)
