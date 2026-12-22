import json
import tempfile
import unittest
from pathlib import Path

from drill_worker import paired_starts
from tactics import summarize


def report(*rows, **overrides):
    return {
        "mode": "duel",
        "opponent_mode": "dummy",
        "engine": "SC2_x64_Base75689",
        "map": "AcropolisAIE.SC2Map",
        "commit_id": "candidate",
        "scenarios": rows,
        **overrides,
    }


def scenario(sid="runby", **overrides):
    return {
        "id": sid,
        "race": "Protoss",
        "enemy_race": "Zerg",
        "category": "runby-defense",
        "scoring_mode": "mineral-defense",
        "terrain": "mineral-line-harass",
        "p1_spec": "12 probe",
        "p2_spec": "6 zergling",
        "p1_start_types": {"probe": 12},
        "p2_start_types": {"zergling": 6},
        "winner": "MicroDummy",
        "win_type": "econ_fail",
        "end_reason": "mineral_defense_complete",
        "net_econ_score": 400,
        "pass_net_econ_min": 480,
        "workers_lost": 3,
        **overrides,
    }


def dual_defense():
    return scenario(
        "sc2-def-dual-workers",
        two_base_valid=True,
        start_loop=72,
        two_base_setup={
            "main": {"xy": [33.5, 138.5], "workers": 8, "attackers": 4, "defenders": 1},
            "natural": {"xy": [51.5, 125.5], "workers": 4, "attackers": 2, "defenders": 0},
        },
        two_base={
            "main": {"workers_lost": 2, "mining_uptime_pct": 69.3, "attack_orders": 10},
            "natural": {"workers_lost": 1, "mining_uptime_pct": 45, "attack_orders": 2},
        },
    )


class TacticsTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)

    def write(self, doc, name="report"):
        path = self.directory / f"{name}.json"
        path.write_text(json.dumps(doc), encoding="utf-8")
        return path

    def pair(self, candidate, baseline):
        return summarize(self.write(candidate), self.write(baseline, "baseline"))

    def test_passed_spell_can_have_a_cooldown_rejection(self):
        row = scenario(
            spell_verified=True,
            p1_command_log=[
                [192, 2346, 1, [7]], [224, 2346, 1, [9]],
                [672, 2346, 6, [7]], [676, 2346, 1, [9]],
                [680, 16, 1, [7]], [692, 2346, 1, [7]],
                [704, 2346, 6, [9]], [720, 11, 6, [9, 7]],
            ],
            p1_ability_windows=[
                {"loop": t, "groups": [{"available": ids, "actors": [[tag]]}]}
                for t, ids, tag in [(672, [2346], 7), (676, [2346], 9),
                                    (680, None, 7), (684, [2346], 7), (724, [2346], 7)]
            ],
        )
        old = scenario(p1_order_samples=[{"ability": 11, "result": 6, "loop": 168}])
        result, = self.pair(report(row), report(old))
        self.assertTrue(result["metrics"]["spell_verified"])
        self.assertIn("cooldown rejection", result["diagnostic"])
        a, b, group = result["metrics"]["cooldown_rejections"]
        self.assertEqual((a["previous_accepted"], a["offered_again"], a["retry"],
                          a["retry_result"]), (192, 684, 692, 1))
        self.assertIsNone(b["retry"])
        self.assertIsNone(b["offered_again"])
        self.assertNotIn("previous_accepted", group)
        sample, = result["baseline_metrics"]["cooldown_rejections"]
        self.assertTrue(sample["sampled"])
        self.assertNotIn("retry", sample)
        self.assertEqual(result["delta"], 0)

    def test_air_attack_checks_each_phase_without_requiring_visible_workers(self):
        row = dual_defense()
        row["elapsed_frames"] = 1124
        for key, line in row["two_base_setup"].items():
            line.update(setup_loop=20, hall_focus_loops=560, fight_loops=1120)
            row["two_base"][key].update(
                attack_orders=2,
                accepted_targets={"hall": 1, "search": 1},
                hall=[{"state": "grounded"}],
            )
        [pair] = self.pair(report(row), report(row))
        self.assertEqual(pair["delta"], 0)
        self.assertIn("1 searching for workers", pair["diagnostic"])
        line = row["two_base"]["natural"]
        for targets in ({"hall": 2}, {"worker": 2}, {"hall": 1, "worker": True},
                        {"hall": 1, "approach": 1}, {"hall": 1, "worker": 2}):
            line["accepted_targets"] = targets
            [pair] = self.pair(report(row), report(row))
            self.assertIsNone(pair["delta"])
            self.assertIn("natural attack targets", pair["diagnostic"])
        line["accepted_targets"] = {"hall": 1, "worker": 1}
        row["two_base_setup"]["natural"]["hall_focus_loops"] = 0
        [pair] = self.pair(report(row), report(row))
        self.assertIn("natural attack schedule", pair["diagnostic"])

    def test_two_base_start_must_match_but_losses_can_move_between_sites(self):
        base, new = dual_defense(), dual_defense()
        new["two_base"]["main"].update(workers_lost=0, mining_uptime_pct=100)
        new["two_base"]["natural"].update(workers_lost=3, attack_orders=7)
        [pair] = self.pair(report(new), report(base))
        self.assertEqual(pair["delta"], 0)
        self.assertEqual(pair["metrics"]["two_base"], new["two_base"])
        self.assertEqual(pair["baseline_metrics"]["two_base"], base["two_base"])
        self.assertIn("natural lost 3/4 workers", pair["diagnostic"])
        new["two_base_setup"]["main"]["xy"][0] += 1
        [pair] = self.pair(report(new), report(base))
        self.assertIsNone(pair["delta"])
        self.assertIn("two_base_setup differs", pair["comparison"])

    def test_starting_angles_flag_variation_without_change_to_the_fixture_gate(self):
        base, new = dual_defense(), dual_defense()
        for row in (base, new):
            row["two_base"]["main"]["release_facing"] = [1.5, 3.0]
        [same] = self.pair(report(new), report(base))
        self.assertNotIn("starting angles", same["diagnostic"])
        new["two_base"]["main"]["release_facing"][0] = 1.75
        [pair] = self.pair(report(new), report(base))
        self.assertIn("starting angles differ or missing at main", pair["diagnostic"])
        self.assertEqual(pair["delta"], 0)

    def test_two_base_start_clock_is_part_of_the_fixture(self):
        row = dual_defense()
        row["start_loop"] = 68
        [pair] = self.pair(report(row), report(dual_defense()))
        self.assertIn("start_loop differs", pair["comparison"])
        self.assertIsNone(pair["delta"])
        del row["start_loop"]
        [pair] = self.pair(report(row), report(dual_defense()))
        self.assertIn("invalid two-base start loop", pair["diagnostic"])
        self.assertIsNone(pair["delta"])

    def test_two_base_reports_the_reason_for_a_rejected_setup(self):
        for valid in (False, True):
            row = dual_defense()
            row["two_base_valid"] = valid
            row["two_base_errors"] = ["natural Battery unpowered"]
            [pair] = self.pair(report(row), report(dual_defense()))
            self.assertEqual(pair["result"], "excluded")
            self.assertIn("natural Battery unpowered", pair["diagnostic"])
            self.assertIsNone(pair["delta"])

    def test_two_base_failures_exclude_only_the_affected_scenario(self):
        for section, field, value in (
            ("two_base_setup", "workers", 0),
            ("two_base_setup", "attackers", True),
            ("two_base_setup", "defenders", -1),
            ("two_base_setup", "xy", [33.5, 138.5]),
            ("two_base_setup", "xy", [None, 1]),
            ("two_base_setup", "xy", [1, float("inf")]),
            ("two_base", "attack_orders", 0),
            ("two_base", "attack_orders", 2.5),
            ("two_base", "mining_uptime_pct", float("nan")),
            ("two_base", "mining_uptime_pct", -0.1),
            ("two_base", "mining_uptime_pct", 101),
            ("two_base", "workers_lost", True),
            ("two_base", "workers_lost", 5),
        ):
            with self.subTest(section=section, field=field, value=value):
                bad = dual_defense()
                bad[section]["natural"][field] = value
                if field == "workers_lost":
                    bad["workers_lost"] = 2 + value
                good = report(scenario(), dual_defense())
                rows = self.pair(good, report(scenario(), bad))
                self.assertEqual(rows[0]["delta"], 0)
                self.assertEqual(rows[1]["baseline_result"], "excluded")
                self.assertIsNone(rows[1]["delta"])

    def test_two_base_evidence_required_even_when_both_arms_lack_it(self):
        row = dual_defense()
        for bad in (
            scenario(row["id"]),
            dict(row, id="alternative", two_base_valid=False),
            dict(row, two_base_setup=None),
            dict(row, two_base={"main": row["two_base"]["main"]}),
            dict(row, two_base=dict(row["two_base"], natural=[])),
            dict(row, workers_lost=4),
        ):
            [pair] = self.pair(report(bad), report(bad))
            self.assertEqual(pair["result"], "excluded")
            self.assertIsNone(pair["delta"])

    def test_compare_only_verified_cloaked_starts(self):
        setup = dict(expected=4, roster_ok=True, observed=4)
        row = scenario(scoring_mode="combat", win_type="ko", cloak_setup=setup, detector_attack_orders={})
        new = dict(row, detector_attack_orders={"35": 4, "50": 1})
        [pair] = self.pair(report(new), report(row))
        self.assertEqual(pair["delta"], 0)
        self.assertIn("5 direct attack orders on detectors (4 from Viking fighters)", pair["diagnostic"])
        self.assertEqual(pair["metrics"]["detector_attack_orders"], new["detector_attack_orders"])
        for failure in (dict(observed=None), dict(observed=3), dict(roster_ok=False)):
            bad = dict(row, cloak_setup=dict(setup, **failure))
            [pair] = self.pair(report(bad), report(bad))
            self.assertIsNone(pair["delta"])
            self.assertIn("cloak", pair["diagnostic"])

    def test_focus_requires_matching_positions_and_reports_changes_on_losses(self):
        stats = dict(survivors=0, before_loss=1, cooldown_rises=3, first_target="widow-mine",
                     first_loss_loop=40, guards_lost=0, cleared=False)
        row = scenario(scoring_mode="combat", focus_check={"shooter": "queen", "guard": "marine",
                       "target": "widow-mine"}, focus_setup={"ours": [[126, 1, 2]]},
                       focus_valid=True, focus=stats, win_type="ko")
        better = dict(row, focus=dict(stats, before_loss=4, first_target="marine", cleared=True))
        [tie] = self.pair(report(better), report(row))
        self.assertEqual(tie["delta"], 0)
        self.assertIn("first observed target marine", tie["diagnostic"])
        from result_pages import drill_details

        page = drill_details([tie]).split('<h2 id="all-drills">')[0]
        self.assertIn("Weapon cooldown rises before first loss 1 to 4", page)
        self.assertIn("First observed target widow-mine to marine", page)
        self.assertIn("widow-mine cleared", page)
        for changed in (dict(focus_valid=False), dict(focus_setup={"ours": [[126, 1, 3]]}),
                        dict(focus=None), dict(focus_check=None)):
            [bad] = self.pair(report(dict(better, **changed)), report(row))
            self.assertIsNone(bad["delta"])

    def test_feint_checks_spawn_but_keeps_different_pursuit_and_outcomes(self):
        stats = dict(withdraw_orders=8, ling_start=17, ling_peak=21, ling_return=4, zealot_peak=12)
        row = scenario(p2_feint_loops=48, feint_setup={"cannon": [6, 0]}, feint_valid=True, feint=stats)
        held = dict(row, feint=dict(stats, zealot_peak=6, ling_return=None),
                    winner="Mothman", win_type="econ_pass", workers_lost=0, net_econ_score=560)
        [pair] = self.pair(report(held), report(row))
        self.assertEqual(pair["delta"], 1)
        self.assertEqual(pair["baseline_metrics"]["feint"]["zealot_peak"], 12)
        self.assertIn("6.0 tiles from Cannon", pair["diagnostic"])
        self.assertIn("unseen", pair["diagnostic"])
        self.assertIn("no return observed", pair["diagnostic"])
        [stationary] = self.pair(report(dict(row, feint=dict(stats, ling_peak=17))), report(row))
        self.assertIn("no retreat observed", stationary["diagnostic"])
        direct = dict(row, p2_feint_loops=0, feint=dict(stats, withdraw_orders=0, ling_peak=None))
        improved = dict(direct, feint=dict(direct["feint"], zealot_peak=6, ling_return=7), p1_lost_val=100)
        [tie] = self.pair(report(improved), report(dict(direct, p1_lost_val=250)))
        self.assertEqual(tie["delta"], 0)
        from result_pages import drill_details

        summary = drill_details([tie]).split('<h2 id="all-drills">')[0]
        self.assertIn("Farthest Zealot from Cannon 12.0 to 6.0 tiles", summary)
        self.assertIn("Closest Zergling to Nexus on approach 4.0 to 7.0 tiles", summary)
        self.assertIn("Our losses in resources 250 to 100", summary)
        for changed in (dict(feint_valid=False), dict(feint_setup={"cannon": [7, 0]}),
                        dict(p2_feint_loops=64), dict(feint=dict(stats, withdraw_orders=0))):
            [pair] = self.pair(report(dict(held, **changed)), report(row))
            self.assertIsNone(pair["delta"])

    def test_only_allow_verified_empty_opposition(self):
        row = scenario(
            scoring_mode="non-combat",
            p2_spec="",
            p2_start_cnt=0,
            p2_start_types={},
            empty_opposition=True,
            scenario_sha256="pinned",
        )
        [pair] = self.pair(report(row), report(row))
        self.assertEqual(pair["delta"], 0)
        for change in [
            {"p2_start_cnt": 1},
            {"scenario_sha256": None},
            {"empty_opposition": False},
            {"scoring_mode": "combat"},
            {"p2_spec": None},
        ]:
            other = dict(row, **change)
            [pair] = self.pair(report(other), report(other))
            self.assertIsNone(pair["delta"])

    def test_paired_spawn_reference_excludes_outcomes(self):
        manifest = {
            "runner_sha256": "abc",
            "catalog_sha256": "def",
            "scenario_ids": ["runby"],
            "duel_seed": 9,
        }
        base = report(scenario(duel_seed=9, p1_start_xy=[33.5, 138.5]), **manifest)
        self.assertEqual(paired_starts(base, manifest), {"runby": [33.5, 138.5]})
        for key, value in [
            ("runner_sha256", "other"),
            ("catalog_sha256", "changed"),
            ("scenario_ids", ["runby", "extra"]),
            ("duel_seed", 8),
        ]:
            with self.assertRaises(ValueError):
                paired_starts(base, {**manifest, key: value})
        for xy in [None, [], [True, 1], [float("nan"), 1]]:
            base["scenarios"][0]["p1_start_xy"] = xy
            with self.assertRaises(ValueError):
                paired_starts(base, manifest)

    def test_weapon_activity_is_kept_separate_for_each_side(self):
        old = {"49": {"unit_samples": 10, "move_order_zero_cooldown": 10}}
        new = {"49": {"unit_samples": 10, "cooldown_rises": 2}}
        [pair] = self.pair(report(scenario(p1_weapon_activity=new)), report(scenario(p1_weapon_activity=old)))
        self.assertEqual(pair["metrics"]["p1_weapon_activity"], new)
        self.assertEqual(pair["baseline_metrics"]["p1_weapon_activity"], old)

    def test_keep_ability_evidence_when_both_sides_lose(self):
        base = scenario(expected_ability_attempted={"2358": 1}, expected_ability_accepted={"2358": 1},
                        p1_ability_accepted={"2358": 1, "401": 2}, spell_verified=True)
        current = scenario(expected_ability_attempted={"2358": 0}, expected_ability_accepted={"2358": 0},
                           p1_ability_accepted={"401": 2}, p1_ability_rejected={"401": 8}, spell_verified=False)
        [pair] = self.pair(report(current), report(base))
        self.assertEqual(pair["delta"], 0)
        self.assertEqual(pair["baseline_metrics"]["expected_ability_accepted"], {"2358": 1})
        self.assertEqual(pair["metrics"]["expected_ability_attempted"], {"2358": 0})
        self.assertEqual(pair["metrics"]["p1_ability_rejected"], {"401": 8})

    def test_blink_orders_keep_requested_and_observed_motion_separate(self):
        base = [{"tag": 5, "requested_gain": 4, "observed_gain": 1}]
        current = [{"tag": 7, "requested_gain": -5, "observed_gain": -4}]
        [pair] = self.pair(report(scenario(p1_blinks=current)), report(scenario(p1_blinks=base)))
        self.assertEqual(pair["baseline_metrics"]["p1_blinks"], base)
        self.assertEqual(pair["metrics"]["p1_blinks"], current)

    def test_do_not_grade_mismatched_spawn_seed_or_harness(self):
        base = scenario(p1_start_xy=[33.5, 138.5], duel_seed=21, arena_cx=80)
        a = report(base, runner_sha256="runner")
        for b in [
            report(dict(base, p1_start_xy=[142.5, 33.5]), runner_sha256="runner"),
            report(dict(base, duel_seed=25), runner_sha256="runner"),
            report(dict(base, arena_cx=82), runner_sha256="runner"),
            report(base, runner_sha256="other"),
        ]:
            [r] = self.pair(a, b)
            self.assertIsNone(r["delta"])
        [r] = self.pair(
            a,
            report(dict(base, rejected_starts=[[142.5, 33.5]]), runner_sha256="runner"),
        )
        self.assertEqual(r["delta"], 0)

    def test_economy_diagnostics_and_revision_delta(self):
        baseline = report(scenario(), commit_id="baseline")
        candidate = report(
            scenario(winner="Mothman", win_type="econ_pass", net_econ_score=490)
        )
        [row] = self.pair(candidate, baseline)
        self.assertEqual(
            (row["result"], row["baseline_result"], row["delta"]), ("win", "loss", 1)
        )
        self.assertIn("net economy 490/480", row["diagnostic"])
        self.assertEqual(row["baseline_provenance"]["commit_id"], "baseline")
        self.assertEqual(len(row["provenance"]["sha256"]), 64)

    def test_surviving_forces_are_outcomes_and_not_fixture_requirements(self):
        base = scenario(scoring_mode="combat", win_type="points", end_reason="max_loops",
                        p1_end_types={"raven": 2}, p2_end_types={"roach": 11},
                        p1_survivor_hp_shortfall=0, p2_survivor_hp_shortfall=35)
        other = dict(base, p1_end_types={"raven": 2, "marine": 9},
                     p2_end_types={"roach": 12}, p2_survivor_hp_shortfall=140)
        [pair] = self.pair(report(other), report(base))
        self.assertEqual(pair["delta"], 0)
        self.assertEqual(pair["baseline_metrics"]["p1_end_types"], {"raven": 2})
        self.assertEqual(pair["metrics"]["p2_survivor_hp_shortfall"], 140)
        self.assertEqual(pair["baseline_metrics"]["p2_survivor_hp_shortfall"], 35)

    def test_mining_measurements_stay_with_their_arm(self):
        base = scenario(minerals_gathered=450, max_idle_cargo_loops=0,
                        idle_mineral_carriers_end=0, mining_uptime_basis="active-order")
        candidate = dict(base, minerals_gathered=370, max_idle_cargo_loops=619,
                         idle_mineral_carriers_end=4)
        [row] = self.pair(report(candidate), report(base))
        self.assertEqual(row["metrics"]["idle_mineral_carriers_end"], 4)
        self.assertEqual(row["metrics"]["max_idle_cargo_loops"], 619)
        self.assertEqual(row["baseline_metrics"]["minerals_gathered"], 450)
        self.assertEqual(row["baseline_metrics"]["idle_mineral_carriers_end"], 0)

    def test_missing_fault_and_capped_combat(self):
        capped = scenario(
            scoring_mode="combat", win_type="points", end_reason="max_loops"
        )
        candidate = report(capped, scenario("fault", timed_out=True), scenario("new"))
        baseline = report(capped, scenario("fault"), scenario("missing"))
        rows = {row["id"]: row for row in self.pair(candidate, baseline)}
        self.assertEqual(rows["runby"]["delta"], 0)
        for sid in ("fault", "missing", "new"):
            self.assertIsNone(rows[sid]["delta"])
        self.assertEqual(rows["fault"]["result"], "fault")
        self.assertEqual(rows["missing"]["result"], "missing")
        self.assertEqual(rows["new"]["baseline_result"], "missing")

    def test_mismatch_blocks_delta(self):
        for candidate, message in (
            (
                report(
                    scenario(pass_net_econ_min=350),
                ),
                "pass_net_econ_min",
            ),
            (report(scenario(), map="Different.SC2Map"), "map"),
            (report(scenario(), commit_id=""), "provenance"),
            (report(scenario(), debug_errors=["failed debug spawn"]), "fault"),
        ):
            with self.subTest(message=message):
                [row] = self.pair(candidate, report(scenario()))
                self.assertIsNone(row["delta"])
                self.assertIn(message, row["diagnostic"])

    def test_self_play_revision_changes_both_players(self):
        duel = scenario(winner="Mothman-P2")
        [row] = self.pair(
            report(duel, opponent_mode="self"),
            report(duel, opponent_mode="self", commit_id="baseline"),
        )
        self.assertEqual(row["result"], "loss")
        self.assertIsNone(row["delta"])
        self.assertIn("self-play opponent", row["diagnostic"])

    def test_duplicate_ids_fail(self):
        with self.assertRaisesRegex(ValueError, "duplicate scenario"):
            summarize(self.write(report(scenario(), scenario())))


if __name__ == "__main__":
    unittest.main()
