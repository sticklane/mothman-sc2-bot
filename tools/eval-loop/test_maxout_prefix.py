from unittest import TestCase

from maxout_prefix import compare, policy_args, verify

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
        self.assertEqual(report["last_common_state"]["tick"], 4)
        for side in report["sides"].values():
            self.assertEqual(side["accepted_workers"], 2)
            self.assertEqual(side["capped_loops"], 8)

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
        self.assertEqual(report["first_command_difference"]["tick"], 12)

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
