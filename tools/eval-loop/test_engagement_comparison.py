import unittest

from engagement_comparison import compare, first_order_change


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
        "charged_events": 1 + active,
        "charged_effective": 1 + active,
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
        skirmish.update(charged_events=3, charged_effective=3)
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
            report.update(forces=[1, 2], charged_events=1, charged_effective=1)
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

    def test_rejects_corruption_and_mismatched_setup(self):
        corruptions = (
            (lambda r: r.update(workers=12), "incomplete worker"),
            (lambda r: r.update(charged_effective=3), "charged receipts"),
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

    def test_first_divergence_only_compares_commands_at_the_same_tick(self):
        before = {"orders": [[8, 23, [1], 3, False]]}
        after = {"orders": [[4, 23, [1], 3, False]]}
        self.assertEqual(
            first_order_change(before, after),
            {"tick": 4, "defend": [], "policy": after["orders"]},
        )
