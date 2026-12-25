import unittest

from engagement_comparison import (
    check_prefix,
    check_raid_exit,
    compare,
    first_order_change,
    summarize,
)


def score(dealt=0):
    return {
        "player_id": 1,
        "score_type": 2,
        "total": 100,
        "killed_value_units": 0,
        "killed_value_structures": 0,
        "total_damage_dealt": {"life": dealt, "shields": 0},
        "total_damage_taken": {"life": 0, "shields": 0},
    }


def trial(policy="defend", gap=4):
    own = [[1, 1, 1, 45, 0, None], [2, 2, 1, 45, 0, None]]
    enemy = [[3, 4, 1, 60, 0, None], [4, 5, 1, 60, 0, None], [5, 6, 1, 60, 0, None]]
    active = policy != "passive"
    return {
        "binary_sha256": "same",
        "seed": 123,
        "race": "Terran",
        "requested": "Terran",
        "policy": policy,
        "gap": gap,
        "caps": [540, 260, 900],
        "active_site": None,
        "status": "verified",
        "started": 12,
        "workers": 13,
        "issued": 0,
        "completed": 8,
        "end_tick": 12,
        "minerals": 50,
        "camera_moves": 3,
        "production_orders": 1,
        "charged_events": int(active),
        "charged_effective": int(active),
        "initial_score": score(),
        "score": score(6 if active else 0),
        "fronts": [
            {
                "guards": [1, 2],
                "attackers": [3, 4, 5],
                "center": [3, 1],
                "initial": [[48, *u[1:4], 0] for u in own + enemy],
                "camera_visits": 1,
                "commands": int(active),
                "first_order": 4 if active else None,
                "first_proposal": 4 if active else None,
                "unfunded_or_filtered_frames": 0,
                "proposed_frames": int(active),
                "first_cooldown": None,
                "first_damage": None,
                "first_observed_order": None,
                "fired_tags": [],
                "guards_lost": [2],
                "confirmed_kills": [4],
                "death_ticks": {"2": 8, "4": 12},
                "orders": [[4, 23, [1], 3, False]] if active else [],
                "admissions": [
                    {
                        "tick": 4,
                        "ability": 23,
                        "proposed": [1, 2],
                        "eligible": [1, 2],
                        "admitted": [1],
                        "omissions": [[2, "ContinueRecovery"]],
                    }
                ]
                if active
                else [],
                "samples": [
                    [4, own, enemy],
                    [8, own[:1], enemy],
                    [12, own[:1], enemy[:1]],
                ],
            }
        ],
    }


class EngagementComparison(unittest.TestCase):
    def test_skirmish_report_can_resume_attack_after_withdrawing(self):
        skirmish = trial("skirmish")
        skirmish.update(charged_events=2, charged_effective=2)
        front = skirmish["fronts"][0]
        front.update(
            commands=2,
            proposed_frames=2,
            first_observed_order=8,
            first_cooldown=12,
            fired_tags=[1],
            orders=[[4, 16, [1], [0, 1], False], [8, 23, [1], 3, False]],
        )
        front["admissions"][0]["ability"] = 16
        front["admissions"].append(
            {
                "tick": 8,
                "ability": 23,
                "proposed": [1],
                "eligible": [1],
                "admitted": [1],
                "omissions": [],
            }
        )
        front["samples"][1][1] = [[1, 1, 1, 45, 0, [16, 0, [0, 1]]]]
        front["samples"][2][1] = [[1, 1, 1, 45, 10, [23, 3, None]]]
        comparison = compare([trial(), skirmish], include_raw=True)[0]
        observed = comparison["policies"]["skirmish"]
        self.assertEqual(observed["first_divergence"]["tick"], 4)
        self.assertEqual(observed["totals"]["fired_guards"], 1)
        self.assertEqual(observed["raw"]["fronts"][0]["orders"][1][1], 23)
        self.assertEqual(comparison["paired_deltas"][0]["after"], "skirmish")

    def test_negative_cooldown_does_not_imply_a_shot(self):
        defend, passive = trial(), trial("passive")
        rows = defend["fronts"][0]["samples"][1][1]
        actor = rows[0] = rows[0].copy()
        actor[4] = -0.46875
        policies = compare([defend, passive])[0]["policies"]
        self.assertEqual(policies["defend"]["totals"]["fired_guards"], 0)
        actor[4] = float("nan")
        with self.assertRaises(ValueError):
            compare([defend, passive])

    def test_compares_paired_reports_and_preserves_visibility_uncertainty(self):
        defend, passive = trial(), trial("passive")
        result = compare([passive, defend], include_raw=True)[0]
        policies = result["policies"]
        site = policies["defend"]["sites"][0]
        self.assertEqual(site["guard_survivors"], [1])
        self.assertEqual(site["confirmed_attacker_deaths"], [4])
        self.assertEqual(site["visible_attacker_survivors"], [3])
        self.assertEqual(site["unknown_attackers"], [5])
        self.assertEqual(site["units"][5]["status"], "unknown")
        self.assertEqual(site["units"][1]["loops_alive_observed"], 8)
        self.assertEqual(site["units"][2]["loops_alive_observed"], 4)
        self.assertEqual(site["omissions"], {"partial": 1, "whole": 0})
        self.assertEqual(policies["defend"]["raw"], defend)
        divergence = policies["passive"]["first_divergence"]
        self.assertEqual(
            (divergence["site"], divergence["tick"], divergence["policy"]), (1, 4, [])
        )
        pair = result["paired_deltas"][0]
        self.assertEqual((pair["before"], pair["after"]), ("defend", "passive"))
        self.assertEqual(pair["score"]["total_damage_dealt"]["life"], -6)
        self.assertEqual(pair["totals"]["partial_omissions"], -1)

    def test_groups_multiple_setups_and_policies_without_defend(self):
        inputs = [trial("assess", 7), trial(), trial("passive"), trial("withdraw", 7)]
        a, b = compare(inputs)
        self.assertEqual((a["gap"], b["gap"]), (4, 7))
        self.assertEqual(list(b["policies"]), ["assess", "withdraw"])
        self.assertIsNone(b["policies"]["withdraw"]["first_order_change_from_defend"])
        with self.assertRaisesRegex(ValueError, "missing paired policy"):
            compare(inputs[:-1])

    def test_counts_whole_omissions_with_variable_force_sizes(self):
        reports = [trial("assess"), trial("passive")]
        for report in reports:
            report.update(forces=[1, 2], charged_events=0, charged_effective=0)
            front = report["fronts"][0]
            front.update(
                guards=[1],
                attackers=[3, 4],
                initial=front["initial"][:1] + front["initial"][2:4],
                guards_lost=[],
                death_ticks={"4": 12},
                orders=[],
                commands=0,
                first_order=None,
                samples=[
                    [tick, own[:1], enemy[:2]] for tick, own, enemy in front["samples"]
                ],
            )
            if front["admissions"]:
                front["admissions"][0].update(
                    proposed=[1], eligible=[1], admitted=[], omissions=[[1, "budget"]]
                )
                front["unfunded_or_filtered_frames"] = 1
        summaries = compare(reports)[0]["policies"]
        self.assertEqual(summaries["assess"]["forces"], (1, 2))
        self.assertEqual(summaries["assess"]["totals"]["whole_omissions"], 1)
        self.assertEqual(summaries["passive"]["totals"]["whole_omissions"], 0)

    def test_admission_targets_match_receipts_for_unit_point_and_none(self):
        for target in (3, [0, 1.25], None):
            with self.subTest(target=target):
                defend = trial()
                front = defend["fronts"][0]
                front["orders"][0][3] = target
                front["admissions"][0]["target"] = target
                summary = compare([defend, trial("passive")])[0]["policies"]["defend"]
                self.assertEqual(
                    summary["sites"][0]["denied_unit_attack_followup"][
                        "actor_attempts"
                    ],
                    0,
                )
                front["admissions"][0]["target"] = 4
                with self.assertRaisesRegex(ValueError, "admissions disagree"):
                    compare([defend, trial("passive")])

    def test_mixed_legacy_and_current_admissions_validate_known_targets(self):
        defend = trial()
        defend.update(charged_events=2, charged_effective=2)
        front = defend["fronts"][0]
        front.update(commands=2)
        front["orders"].append([4, 23, [1], 4, False])
        front["admissions"].append(dict(front["admissions"][0], target=4))
        compare([defend, trial("passive")])
        front["admissions"][1]["target"] = 5
        with self.assertRaisesRegex(ValueError, "admissions disagree"):
            compare([defend, trial("passive")])

    def test_denied_attack_followup_requires_target_telemetry(self):
        defend = trial()
        defend.update(charged_events=0, charged_effective=0)
        front = defend["fronts"][0]
        front.update(
            orders=[],
            commands=0,
            first_order=None,
            unfunded_or_filtered_frames=1,
            first_observed_order=4,
            first_cooldown=4,
            fired_tags=[1, 2],
        )
        row = front["admissions"][0]
        row.update(admitted=[], omissions=[[1, "budget"], [2, "budget"]])
        front["samples"][0][1] = [
            [1, 1, 1, 45, 2, [3674, 3, None]],
            [2, 2, 1, 45, 12, [23, 4, None]],
        ]
        front["samples"][1][1] = [[1, 1, 1, 45, -0.4, None]]
        front["samples"][2][1] = [[1, 1, 1, 45, 4, [23, 4, None]]]

        def followup():
            return summarize(defend)["sites"][0]["denied_unit_attack_followup"]

        self.assertIsNone(followup())
        for malformed in (True, 0, [1], [1, float("nan")], {"tag": 3}):
            row["target"] = malformed
            with (
                self.subTest(malformed=malformed),
                self.assertRaisesRegex(ValueError, "invalid admission target"),
            ):
                followup()

        row["target"] = 3
        front["admissions"].append(row.copy())
        self.assertEqual(
            followup(),
            {
                "actor_attempts": 2,
                "missing_actor_at_denial": 0,
                "already_attacking_target": 1,
                "cooldown_rises_within_8_loops": 1,
                "already_attacking_target_with_cooldown_rise": 1,
                "incomplete_followup": 1,
            },
        )
        # A point command is checked but supplies no unit-target attempts.
        row["target"] = [0, 1.5]
        front["admissions"][1]["target"] = [0, 1.5]
        self.assertEqual(followup()["actor_attempts"], 0)

    def test_rejects_corruption_and_mismatched_setup(self):
        corruptions = (
            (lambda r: r.update(workers=12), "incomplete worker"),
            (lambda r: r.update(charged_effective=3), "charged receipts"),
            (lambda r: r.update(production_orders=0), "charged receipts"),
            (
                lambda r: r.update(charged_events=2, charged_effective=2),
                "charged receipts",
            ),
            (lambda r: r.update(binary_sha256="different"), "unmatched setup"),
            (lambda r: r.update(fixture="different"), "unmatched setup"),
            (
                lambda r: r["score"]["total_damage_dealt"].update(life=float("nan")),
                "invalid score",
            ),
            (
                lambda r: r["initial_score"]["total_damage_dealt"].update(life=20),
                "score decreased",
            ),
            (lambda r: r["fronts"][0]["samples"].reverse(), "out of order"),
            (
                lambda r: r["fronts"][0]["admissions"][0].update(
                    admitted=[2], omissions=[[1, "x"]]
                ),
                "admissions disagree",
            ),
        )
        for mutate, message in corruptions:
            with (
                self.subTest(message=message),
                self.assertRaisesRegex(ValueError, message),
            ):
                changed = trial("withdraw")
                mutate(changed)
                compare([trial(), changed])

    def test_shared_clock_includes_the_first_intervention_at_every_site(self):
        left, right = trial(), trial("split-fire")
        left["fronts"].append(trial()["fronts"][0])
        right["fronts"].append(trial()["fronts"][0])
        sample = right["fronts"][1]["samples"][1]
        sample[2] = sample[2].copy()
        right["fronts"][1]["samples"][1][2][0] = [3, 6, 1, 60, 0, None]
        with self.assertRaisesRegex(ValueError, "front 2 observations"):
            check_prefix(left, right, {"tick": 8})
        self.assertEqual(check_prefix(left, right, {"tick": 4})["through"], 4)
        with self.assertRaisesRegex(ValueError, "front 2 observations"):
            check_prefix(left, right, None)

    def test_first_divergence_only_compares_commands_at_the_same_tick(self):
        before = {"orders": [[8, 23, [1], 3, False]]}
        after = {"orders": [[4, 23, [1], 3, False]]}
        self.assertEqual(
            first_order_change(before, after),
            {"tick": 4, "defend": [], "policy": after["orders"]},
        )


class RaidExitTests(unittest.TestCase):
    def test_exit_requires_the_actual_command_same_prefix_and_local_loss(self):
        base = trial()
        arm = trial("break-off")
        move = {"tick": 8, "site": 1, "policy": [[8, 16, [1], [7, 7], False]]}
        front = arm["fronts"][0]
        front["death_ticks"] = {"2": 8}
        check_raid_exit(base, arm, move)
        for deaths in ({}, {"2": 12}, {"2": 4, "3": 8}):
            front["death_ticks"] = deaths
            with self.assertRaisesRegex(ValueError, "unanswered"):
                check_raid_exit(base, arm, move)
        arm["policy"] = "stop-on-loss"
        with self.assertRaisesRegex(ValueError, "command"):
            check_raid_exit(base, arm, move)
        front["samples"][0][1][0][1] += 1
        with self.assertRaisesRegex(ValueError, "observations"):
            check_raid_exit(base, arm, move)
