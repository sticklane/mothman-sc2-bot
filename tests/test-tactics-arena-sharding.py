#!/usr/bin/env python3
"""Unit tests for Tactics Arena deterministic sharding, revision attribution, and JSONL streaming."""

from __future__ import annotations

import argparse
import importlib.util
import io
import json
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
ARENA_SCRIPT = REPO_ROOT / "tools" / "sc2-tactics-arena.py"
SCENARIOS_JSON = REPO_ROOT / "tools" / "arena-scenarios.json"


def _load_arena_module():
    mod_name = "_sc2_tactics_arena_sharding_test_mod"
    if mod_name in sys.modules:
        return sys.modules[mod_name]
    spec = importlib.util.spec_from_file_location(mod_name, ARENA_SCRIPT)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[mod_name] = mod
    spec.loader.exec_module(mod)
    return mod


class TestFixedTwoBaseRelease(unittest.TestCase):
    def setUp(self):
        self.arena = _load_arena_module()
        self.release = self.arena.TwoBaseRelease(380)
        self.scenario = SimpleNamespace(paired_mining=False, p1_natural_units=[("scv", 1, 0, 0)])

    def test_setup_readiness_never_moves_the_worker_spawn(self):
        due = self.arena.mining_spawn_due
        self.assertEqual((self.release.worker_spawn, self.release.gather, self.release.dispatch),
                         (364, 368, 376))
        self.assertFalse(due(self.scenario, 356, 360, self.release))
        self.assertTrue(due(self.scenario, 356, 364, self.release))
        self.assertTrue(due(self.scenario, 360, 364, self.release))
        with self.assertRaisesRegex(ValueError, "Missed fixed worker spawn"):
            due(self.scenario, 364, 364, self.release)
        with self.assertRaisesRegex(ValueError, "Missed fixed worker spawn"):
            due(self.scenario, 356, 368, self.release)
        self.assertTrue(due(self.scenario, 364, 368, None))

    def test_both_lines_must_gather_on_the_fixed_loop(self):
        dual = SimpleNamespace(valid=True, errors=[], dispatch={"main": (368, {}), "natural": (368, {})})
        self.release.verify_mining(dual)
        dual.dispatch["natural"] = (372, {})
        with self.assertRaisesRegex(ValueError, "expected Gather at 368"):
            self.release.verify_mining(dual)
        for invalid in (None, SimpleNamespace(valid=False, errors=["incomplete"], dispatch={})):
            with self.assertRaisesRegex(ValueError, "Invalid fixed mining release"):
                self.release.verify_mining(invalid)

    def test_facing_stays_with_the_owner_units_and_preserves_old_snapshot_shape(self):
        from s2clientprotocol import raw_pb2

        p1 = [raw_pb2.Unit(tag=17, unit_type=48, facing=1.25, weapon_cooldown=3.5)]
        p2 = [raw_pb2.Unit(tag=23, unit_type=105, facing=2.5)]
        for facing in (False, True):
            snap = self.arena.FightSnapshots(380, 4, (1, 1), unit_facing=facing)
            snap.observe(380, p1, p2, 380)
            self.assertEqual(snap.start["p2_source"], "owner")
            self.assertEqual(snap.start["p1"][0]["tag"], 17)
            self.assertEqual(snap.start["p2"][0]["tag"], 23)
            self.assertEqual(snap.start["p1"][0].get("facing"), 1.25 if facing else None)
            self.assertEqual(snap.start["p2"][0].get("facing"), 2.5 if facing else None)
            self.assertEqual(snap.start["p1"][0].get("weapon_cooldown"), 3.5 if facing else None)


class TestRunbyWindow(unittest.TestCase):
    def setUp(self):
        self.arena = _load_arena_module()
        self.scen = SimpleNamespace(max_loops=960, pass_workers_killed_min=3)
        self.state = dict(p2_w_start_cnt=16, p2_w_alive_cnt=16, p1_combat_alive_cnt=2,
                          p1_start_val=500, p1_rem_val=500, p2_start_val=1100, p2_rem_val=800)
        self.units = [SimpleNamespace(unit_type=689)]

    def stop(self, elapsed, quiet):
        return self.arena.runby_stop(self.scen, self.state, self.units, elapsed, quiet)

    def test_redeploy_then_kill_workers(self):
        self.assertEqual(self.stop(312, 164), (None, 0))
        self.assertNotIn("runby_first_lull", self.state)
        self.assertEqual(self.stop(316, 168), (None, 0))
        first = self.state["runby_first_lull"]
        self.assertEqual(first["elapsed_frames"], 316)
        self.assertEqual(first["runby_score"], 150)
        self.assertFalse(first["passed"])
        self.state.update(p2_w_alive_cnt=13, p2_rem_val=650, p1_rem_val=250)
        self.assertEqual(self.stop(800, 200), (None, 0))
        self.assertIs(self.state["runby_first_lull"], first)
        self.assertEqual(self.stop(960, 360), ("runby_complete", 0))
        result = self.arena.runby_result(self.scen, self.state)
        self.assertTrue(result["passed"])
        self.assertEqual(result["runby_score"], 325)
        row = self.arena.format_stream_jsonl_record(dict(
            result, runby_first_lull=first, runby_workers_after_lull=3))
        self.assertFalse(row["runby_first_lull"]["passed"])
        self.assertEqual(row["runby_workers_after_lull"], 3)
        self.assertEqual(row["enemy_workers_killed"], 3)

    def test_late_losses_can_reverse_a_pass(self):
        self.state.update(p2_w_alive_cnt=13, p2_rem_val=950, p1_start_val=600, p1_rem_val=600)
        self.assertEqual(self.stop(300, 180), (None, 0))
        self.assertTrue(self.state["runby_first_lull"]["passed"])
        self.state.update(p1_combat_alive_cnt=0, p1_rem_val=0)
        self.assertEqual(self.stop(320, 0), ("runby_raiders_spent", 0))
        self.assertFalse(self.arena.runby_result(self.scen, self.state)["passed"])

    def test_fixed_window_survives_either_side_wiping_and_records_first_clear(self):
        self.scen.fixed_runby_window = True
        self.state.update(p1_combat_alive_cnt=0)
        self.assertEqual(self.stop(300, 0), (None, 0))
        self.state.update(p2_w_alive_cnt=0)
        self.assertEqual(self.stop(400, 0), (None, 0))
        self.assertEqual(self.stop(960, 0), ("runby_complete", 0))
        self.assertEqual(self.state["runby_workers_cleared"], 400)

    def test_window_needs_the_owner_roster_and_economy_on_the_deadline(self):
        state = dict(fight_start_loop=176, runby_start_valid=True, p2_own_units_loop=1136,
                     runby_minerals_loop=1136, runby_hall=0., runby_hall_lost=820)
        report = self.arena.runby_window(state, 960, 960)
        self.assertTrue(report["complete"])
        self.assertEqual(report["hall_lost_at"], 820)
        self.assertIsNone(report["workers_cleared_at"])
        for change in (dict(p2_own_units_loop=1132), dict(runby_minerals_loop=1132),
                       dict(runby_start_valid=False), dict(runby_hall=None)):
            self.assertFalse(self.arena.runby_window(state | change, 960, 960)["complete"])
        self.assertFalse(self.arena.runby_window(state, 960, 1120)["complete"])

    def test_terminal_states_and_reinforcement_grace(self):
        self.state.update(p1_combat_alive_cnt=0)
        for types, limit in [([81, 133], 448), ([142], 560), ([95], 560)]:
            self.units = [SimpleNamespace(unit_type=t, passengers=[1]) for t in types]
            self.assertEqual(self.stop(limit - 1, 200), (None, 0))
            self.assertEqual(self.stop(limit, 200), ("runby_raiders_spent", 0))
        self.state.update(p2_w_alive_cnt=0)
        self.assertEqual(self.stop(960, 200), ("runby_workers_wiped", 1))
        self.assertNotIn("runby_first_lull", self.state)


class TestTacticsArenaShardingAndStreaming(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.arena = _load_arena_module()
        cls.all_specs = cls.arena.load_scenarios(str(SCENARIOS_JSON), REPO_ROOT)
        cls.core_specs = cls.arena.filter_scenarios(
            cls.all_specs, "all", "", "", "", "", "all", "", "core"
        )

    def test_packaged_challenger_needs_no_racket_installation(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            (root / "bots/candidate").mkdir(parents=True)
            (root / "bots/candidate/Mothman-ZR").touch()
            (root / "bots/roster.json").write_text(json.dumps([{
                "name": "candidate", "entrypoint": "Mothman-ZR",
                "type": "cpplinux", "race": "Z", "continuous_clock": True,
            }]))
            (root / "map.SC2Map").touch()
            args = argparse.Namespace(
                repo_dir=work, maps_dir=work, arena_dir=work, map="map.SC2Map",
                challenger="candidate", mode="duel", opponent="dummy", image="sc2",
                step_size=4,
            )
            response = SimpleNamespace(returncode=0, stdout='{"scenarios":[]}')
            with mock.patch.object(self.arena, "DEFAULT_REPO_DIR", root), mock.patch.object(
                self.arena.subprocess, "run", return_value=response
            ) as launch:
                self.arena.run_single_container(args, "Zerg")
            command = launch.call_args.args[0]
            self.assertIn("DRILL_CONTINUOUS_CLOCK=1", command)
            self.assertIn(f"{root}/bots/candidate:/challenger:ro", command)
            self.assertFalse(any(":/usr/local/bin/racket" in arg for arg in command))

    def test_paired_duels_start_fresh(self):
        batches = self.arena.partition_duel_batches(self.all_specs, max_batch_size=1)
        self.assertEqual(sorted(s.id for s in self.all_specs),
                         sorted(batch[-1][0].id for batch in batches))
        self.assertTrue(all(len(batch[-1]) == 1 for batch in batches))

    def test_related_duel_uses_observed_spawn_without_mutating_other_jobs(self):
        spec = SimpleNamespace(id="cover", start_like="raid")
        reference = mock.Mock()
        xy = [33.5, 138.5]
        other = [142.5, 33.5]
        reference.result.return_value = {"scenarios": [{"id": "raid", "p1_start_xy": xy}]}
        args = argparse.Namespace(paired_starts={"another": other})
        with mock.patch.object(self.arena, "run_single_container") as launch:
            self.arena.run_related_duel(reference, spec, args, "Protoss")
            self.assertEqual(launch.call_args.args[0].paired_starts, {"another": other, "cover": xy})
            self.assertEqual(args.paired_starts, {"another": other})
            args.paired_starts["cover"] = other
            self.arena.run_related_duel(reference, spec, args, "Protoss")
            self.assertEqual(launch.call_args.args[0].paired_starts["cover"], other)

    def test_related_duel_reports_final_draw_and_missing_reference(self):
        spec = SimpleNamespace(id="cover", start_like="raid")
        rows = {"cover": {"p1_start_xy": [33.5, 138.5]}}
        for xy, matched in ((None, None), ([142.5, 33.5], False), ([33.5, 138.5], True)):
            if xy:
                rows["raid"] = {"p1_start_xy": xy}
            self.arena.record_related_starts([spec], rows)
            self.assertIs(rows["cover"]["same_start"], matched)

    def test_income_and_casualties_compare_only_matched_spawns(self):
        spec = SimpleNamespace(id="cover", start_like="raid")
        for xy, same in (([142.5, 33.5], False), ([33.5, 138.5], True)):
            raid = dict(p1_start_xy=[33.5, 138.5], scoring_mode="mineral-defense",
                        workers_lost=11, minerals_gathered=125, mining_uptime_pct=None)
            cover = dict(raid, p1_start_xy=xy, workers_lost=2, minerals_gathered=535)
            self.arena.record_related_starts([spec], {"raid": raid, "cover": cover})
            if same:
                self.assertEqual(cover["mineral_defense_delta"], {"workers_lost": -9, "minerals_gathered": 410})
            else:
                self.assertNotIn("mineral_defense_delta", cover)

    def test_scheduled_mineral_controls_request_the_attacked_base(self):
        by_id = {s.id: s for s in self.all_specs}
        incidents = json.loads((REPO_ROOT / "tools/eval-loop/incidents.json").read_text())
        paired = {"solo-oracle", "reaper-plateau", "air-evacuation", "cannon-pursuit"}
        for incident in incidents:
            if incident["id"] in paired:
                self.assertEqual(by_id[incident["control"]].start_like, incident["scenario"])
                paired.remove(incident["id"])
        self.assertFalse(paired)

    def test_oracle_controls_keep_other_factors_fixed(self):
        by_id = {s.id: s for s in self.all_specs}
        attack = by_id["sc2-def-rd29-pvp-oracle-probe-recovery"]
        controls = [s for s in self.all_specs if s.start_like == attack.id]
        self.assertEqual(len(controls), 3)
        for control in controls:
            for key in ("p2_units", "max_loops", "terrain", "scoring_mode", "pass_net_econ_min"):
                self.assertEqual(getattr(control, key), getattr(attack, key))
            self.assertEqual(control.p1_units[:-1], attack.p1_units)
            self.assertEqual(control.p1_units[-1][:2], ("stalker", 2))
        self.assertEqual(len({s.p1_units[-1][2:] for s in controls}), 3)

    def test_unplayed_lobby_retry_and_final_attempt(self):
        rejected = {"rejected_start": [142.5, 33.5]}
        played = {"scenarios": [{"winner": "MicroDummy"}]}
        launch = mock.Mock(side_effect=[rejected, played])
        result = self.arena.launch_paired_duel(["duel"], [33.5, 138.5], launch)
        self.assertEqual(result["scenarios"][0]["rejected_starts"], [[142.5, 33.5]])
        self.assertEqual(launch.call_count, 2)
        launch = mock.Mock(side_effect=[rejected] * 3 + [played])
        self.arena.launch_paired_duel(["duel"], [33.5, 138.5], launch)
        self.assertIn("--expected-start", launch.call_args.args[0])
        launch = mock.Mock(side_effect=[rejected] * 6 + [played])
        self.arena.launch_paired_duel(["duel"], [33.5, 138.5], launch)
        self.assertEqual(launch.call_args_list[0].args[0][-3:], ["--expected-start", "33.5", "138.5"])
        self.assertEqual(launch.call_args.args[0], ["duel"])
        with self.assertRaises(ValueError):
            self.arena.launch_paired_duel([], [33.5, 138.5], lambda _: {**rejected, **played})
        with self.assertRaises(ValueError):
            self.arena.launch_paired_duel([], None, lambda _: rejected)

    def test_slow_lobbies_and_final_loss_are_never_retried(self):
        played = {"scenarios": [{"winner": "MicroDummy"}]}
        reject = {"rejected_start": [142.5, 33.5]}
        launch = mock.Mock(side_effect=[reject, played])
        with mock.patch.object(self.arena.time, "monotonic", side_effect=[0, 1, 180]):
            result = self.arena.launch_paired_duel(["duel"], [33.5, 138.5], launch)
        self.assertEqual(launch.call_count, 2)
        self.assertEqual(launch.call_args.args[0], ["duel"])
        self.assertEqual(result["scenarios"][0]["winner"], "MicroDummy")
        self.assertEqual(result["scenarios"][0]["rejected_starts"], [reject["rejected_start"]])
        launch = mock.Mock(return_value={**reject, "scenarios": []})
        with self.assertRaises(ValueError):
            self.arena.launch_paired_duel(["duel"], [33.5, 138.5], launch)
        launch.assert_called_once()

    def test_shard_completeness_disjointness_and_balance_core_and_all(self) -> None:
        for suite_name, full_specs, shard_counts in (
            ("core", self.core_specs, (1, 4, 6)),
            ("all", self.all_specs, (1, 6, 12)),
        ):
            full_ids = [s.id for s in full_specs]
            for sc in shard_counts:
                shards = [
                    self.arena.shard_scenarios(full_specs, si, sc)
                    for si in range(sc)
                ]
                seen: list[str] = []
                sizes = [len(sh) for sh in shards]
                self.assertLessEqual(
                    max(sizes) - min(sizes),
                    1,
                    f"{suite_name}/{sc} shard sizes imbalanced: {sizes}",
                )
                for si, sh in enumerate(shards):
                    sh_ids = [s.id for s in sh]
                    self.assertEqual(
                        sh_ids,
                        full_ids[si::sc],
                        f"{suite_name}/{sc} shard {si} does not match interleaved slice",
                    )
                    if sc in (4, 6, 12):
                        races = {s.our_race for s in sh}
                        self.assertEqual(
                            races,
                            {"Protoss", "Terran", "Zerg"},
                            f"{suite_name}/{sc} shard {si} missing race balance: {races}",
                        )
                    seen.extend(sh_ids)
                self.assertEqual(len(seen), len(full_ids), f"{suite_name}/{sc} total mismatch")
                self.assertEqual(len(set(seen)), len(full_ids), f"{suite_name}/{sc} duplicate across shards")
                self.assertEqual(set(seen), set(full_ids), f"{suite_name}/{sc} union != full list")

    def test_shard_validation_and_empty_trailing_shards(self) -> None:
        small = self.core_specs[:3]
        self.assertEqual(len(self.arena.shard_scenarios(small, 0, 5)), 1)
        self.assertEqual(len(self.arena.shard_scenarios(small, 2, 5)), 1)
        self.assertEqual(self.arena.shard_scenarios(small, 3, 5), [])
        self.assertEqual(self.arena.shard_scenarios(small, 4, 5), [])

        with self.assertRaises(ValueError):
            self.arena.shard_scenarios(small, 0, 0)
        with self.assertRaises(ValueError):
            self.arena.shard_scenarios(small, -1, 2)
        with self.assertRaises(ValueError):
            self.arena.shard_scenarios(small, 2, 2)

    def test_snapshot_meta_reading_and_vcs_fallbacks(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            snap_dir = Path(td)
            meta = {
                "rev_id": "qvnkuuus_c5b0f54d",
                "jj_change_id": "qvnkuuus",
                "commit_id": "c5b0f54d",
                "label": "iter88e-ship28",
                "created_at": "2026-11-27T19:35:00Z",
                "parent_commit": "d18f38a3",
            }
            (snap_dir / ".snapshot_meta.json").write_text(json.dumps(meta), encoding="utf-8")
            got = self.arena.read_repo_revision_meta(snap_dir)
            self.assertEqual(got["rev_id"], "qvnkuuus_c5b0f54d")
            self.assertEqual(got["commit_id"], "c5b0f54d")
            self.assertEqual(got["rev_label"], "iter88e-ship28")

            # Partial metadata (commit_id + rev_label alias)
            (snap_dir / ".snapshot_meta.json").write_text(
                json.dumps({"commit_id": "deadbeef", "rev_label": "canary"}),
                encoding="utf-8",
            )
            got2 = self.arena.read_repo_revision_meta(snap_dir)
            self.assertEqual(got2["rev_id"], "deadbeef")
            self.assertEqual(got2["commit_id"], "deadbeef")
            self.assertEqual(got2["rev_label"], "canary")

        # Empty non-VCS directory returns clean unknown fallback
        with tempfile.TemporaryDirectory() as td_empty:
            got_empty = self.arena.read_repo_revision_meta(Path(td_empty))
            self.assertEqual(got_empty, {"rev_id": "unknown", "commit_id": "unknown", "rev_label": ""})

        # Live repo without .snapshot_meta.json falls back cleanly to jj/git
        got_repo = self.arena.read_repo_revision_meta(REPO_ROOT)
        self.assertTrue(got_repo["rev_id"] and got_repo["rev_id"] != "unknown")
        self.assertTrue(got_repo["commit_id"] and got_repo["commit_id"] != "unknown")

    def test_stream_jsonl_formatting_step_p95_and_atomic_append(self) -> None:
        self.assertEqual(self.arena.compute_step_p95_ms([]), 0.0)
        samples = [float(i) for i in range(1, 21)]  # 1..20 -> p95 index 18 -> 19.0
        self.assertAlmostEqual(self.arena.compute_step_p95_ms(samples), 19.0, places=2)

        rev_meta = {"rev_id": "rev_abc123", "commit_id": "abc123", "rev_label": "loop88e"}
        rec_pass = {
            "id": "sc2-zvz-m02-roach-ravager-bile-concave",
            "tier": "canonical",
            "category": "kiting-concave",
            "terrain": "open",
            "fast_core": True,
            "scoring_mode": "combat",
            "opponent_mode": "dummy",
            "race": "Zerg",
            "enemy_race": "Zerg",
            "bot": "Mothman-Z",
            "p2_bot": "MicroDummy",
            "winner": "Mothman",
            "win_type": "ko",
            "end_reason": "ko_eliminated",
            "trade_ratio": 2.09,
            "p1_lost_val": 900.0,
            "p2_lost_val": 1880.0,
            "our_surviving_val": 1450.0,
            "enemy_surviving_val": 0.0,
            "win_margin": 1450.0,
            "loops_simulated": 404,
            "wall_ms": 812.5,
            "step_p95_ms": 6.42,
            "allow_macro": False,
            "macro_ability_cmds": 0,
            "spell_verified": True,
            "concave_arc_width": 6.2,
            "role_inversion_pct": 0.0,
            "anti_splash_clump_score": 0.5,
            "dps_active_pct": 94.0,
        }
        rec_self_loss = dict(rec_pass)
        rec_self_loss.update(
            {
                "id": "sc2-pvp-m02-shield-battery-overcharge-hold",
                "opponent_mode": "self",
                "winner": "Mothman-P2",
                "our_surviving_val": 100.0,
                "enemy_surviving_val": 950.0,
                "win_margin": -850.0,
            }
        )

        with tempfile.TemporaryDirectory() as td:
            sp = Path(td) / "sub" / "stream.jsonl"
            p1 = self.arena.append_stream_jsonl_record(
                sp, rec_pass, rev_meta=rev_meta, opp_mode="dummy", shard_index=1, shard_count=6
            )
            p2 = self.arena.append_stream_jsonl_record(
                sp, rec_self_loss, rev_meta=rev_meta, opp_mode="self", shard_index=1, shard_count=6
            )
            self.assertTrue(p1["passed"])
            self.assertFalse(p2["passed"])
            self.assertEqual(p1["rev_id"], "rev_abc123")
            self.assertEqual(p1["scenario_id"], rec_pass["id"])
            self.assertEqual(p1["elapsed_frames"], 404)
            self.assertEqual(p1["our_surviving_val"], 1450.0)
            self.assertEqual(p1["enemy_surviving_val"], 0.0)
            self.assertEqual(p1["win_margin"], 1450.0)
            self.assertEqual(p1["step_p95_ms"], 6.42)
            self.assertEqual(p1["shard_index"], 1)
            self.assertEqual(p1["shard_count"], 6)
            self.assertTrue(p1["finished_at"])

            raw_lines = sp.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(raw_lines), 2)
            # Compact JSONL (no pretty whitespace indentation)
            self.assertNotIn("\n", raw_lines[0])
            self.assertNotIn(": ", raw_lines[0])
            parsed = [json.loads(line) for line in raw_lines]
            self.assertEqual(parsed[0]["scenario_id"], rec_pass["id"])
            self.assertEqual(parsed[1]["scenario_id"], rec_self_loss["id"])
            self.assertEqual(parsed[1]["passed"], False)

    def test_host_driver_sharded_out_and_stream_jsonl_mocked(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp_dir = Path(td)
            snap_dir = tmp_dir / "snap"
            snap_dir.mkdir()
            (snap_dir / ".snapshot_meta.json").write_text(
                json.dumps(
                    {
                        "rev_id": "snap88e_abcd1234",
                        "commit_id": "abcd1234",
                        "label": "daemon-test",
                    }
                ),
                encoding="utf-8",
            )
            out_json = tmp_dir / "shard2.json"
            stream_jsonl = tmp_dir / "shard2.jsonl"
            expected_shard = self.arena.shard_scenarios(self.core_specs, 2, 6)
            expected_ids = [s.id for s in expected_shard]
            specs_by_id = {s.id: s for s in self.core_specs}

            def _fake_container(
                args,
                race,
                save_replays_dir=None,
                enemy_race="",
                scenario_ids=None,
                batch_tag="",
                map_override="",
                rev_meta=None,
            ):
                rows = []
                for sid in (scenario_ids or []):
                    sp_spec = specs_by_id[sid]
                    rec = {
                        "id": sid,
                        "tier": sp_spec.tier,
                        "category": sp_spec.category,
                        "terrain": sp_spec.terrain,
                        "fast_core": sp_spec.fast_core,
                        "scoring_mode": sp_spec.scoring_mode,
                        "opponent_mode": args.opponent,
                        "race": sp_spec.our_race,
                        "enemy_race": sp_spec.enemy_race,
                        "bot": f"Mothman-{sp_spec.our_race[0]}",
                        "p2_bot": "MicroDummy",
                        "winner": "Mothman",
                        "win_type": "ko",
                        "end_reason": "ko_eliminated",
                        "p1_lost_val": 200.0,
                        "p2_lost_val": 600.0,
                        "our_surviving_val": 800.0,
                        "enemy_surviving_val": 0.0,
                        "win_margin": 800.0,
                        "trade_ratio": 3.0,
                        "mothman_attack_unit_cmds": 40,
                        "mothman_move_unit_cmds": 5,
                        "mothman_spell_unit_cmds": 2,
                        "allow_macro": sp_spec.allow_macro,
                        "macro_buildings_built": 0,
                        "macro_workers_trained": 0,
                        "macro_ability_cmds": 0,
                        "loops_simulated": 200,
                        "step_p95_ms": 4.25,
                        "wall_ms": 350.0,
                    }
                    rows.append(rec)
                    if getattr(args, "stream_jsonl", ""):
                        self.arena.append_stream_jsonl_record(
                            args.stream_jsonl,
                            rec,
                            rev_meta=rev_meta,
                            opp_mode=args.opponent,
                            shard_index=args.shard_index,
                            shard_count=args.shard_count,
                        )
                return {"scenarios": rows}

            args = argparse.Namespace(
                mode="duel",
                opponent="dummy",
                suite="core",
                category="",
                race="all",
                enemy_race="",
                scenarios=str(SCENARIOS_JSON),
                scenario="",
                terrain="",
                source="",
                tier="all",
                scenario_ids="",
                shard_index=2,
                shard_count=6,
                stream_jsonl=str(stream_jsonl),
                workers=2,
                map="AcropolisAIE.SC2Map",
                step_size=4,
                image="mock",
                repo_dir=str(snap_dir),
                maps_dir=str(tmp_dir),
                arena_dir=str(tmp_dir),
                out=str(out_json),
                compare="",
                render_dir="",
                save_replays_dir="",
                list=False,
                validate=False,
            )
            buf = io.StringIO()
            with mock.patch.object(self.arena, "run_single_container", side_effect=_fake_container):
                with redirect_stdout(buf):
                    rc = self.arena.run_host_driver(args)
            self.assertEqual(rc, 0)
            rep = json.loads(out_json.read_text(encoding="utf-8"))
            self.assertEqual(rep["rev_id"], "snap88e_abcd1234")
            self.assertEqual(rep["commit_id"], "abcd1234")
            self.assertEqual(rep["rev_label"], "daemon-test")
            self.assertEqual(rep["shard_index"], 2)
            self.assertEqual(rep["shard_count"], 6)
            self.assertEqual([s["id"] for s in rep["scenarios"]], expected_ids)
            self.assertEqual(rep["summary"]["total"], len(expected_ids))

            stream_rows = [
                json.loads(line)
                for line in stream_jsonl.read_text(encoding="utf-8").splitlines()
                if line.strip()
            ]
            self.assertEqual(len(stream_rows), len(expected_ids))
            self.assertEqual({r["scenario_id"] for r in stream_rows}, set(expected_ids))
            self.assertTrue(all(r["rev_id"] == "snap88e_abcd1234" for r in stream_rows))
            self.assertTrue(all(r["shard_index"] == 2 and r["shard_count"] == 6 for r in stream_rows))

            # Empty trailing shard (shard_index=5, shard_count=6 on 2 scenario IDs) exits cleanly
            args_empty = argparse.Namespace(**vars(args))
            args_empty.scenario_ids = ",".join(expected_ids[:2])
            args_empty.shard_index = 5
            args_empty.shard_count = 6
            args_empty.out = str(tmp_dir / "empty_shard.json")
            buf2 = io.StringIO()
            with redirect_stdout(buf2):
                rc2 = self.arena.run_host_driver(args_empty)
            self.assertEqual(rc2, 0)
            rep2 = json.loads((tmp_dir / "empty_shard.json").read_text(encoding="utf-8"))
            self.assertEqual(rep2["summary"]["total"], 0)
            self.assertEqual(rep2["scenarios"], [])
            self.assertEqual(rep2["rev_id"], "snap88e_abcd1234")

    def test_host_driver_list_with_sharding(self) -> None:
        listed_union: list[str] = []
        for si in range(6):
            args = argparse.Namespace(
                mode="duel",
                opponent="dummy",
                suite="core",
                category="",
                race="all",
                enemy_race="",
                scenarios=str(SCENARIOS_JSON),
                scenario="",
                terrain="",
                source="",
                tier="all",
                scenario_ids="",
                shard_index=si,
                shard_count=6,
                stream_jsonl="",
                workers=1,
                map="AcropolisAIE.SC2Map",
                step_size=4,
                image="mock",
                repo_dir=str(REPO_ROOT),
                maps_dir=str(REPO_ROOT),
                arena_dir=str(REPO_ROOT),
                out="",
                compare="",
                render_dir="",
                save_replays_dir="",
                list=True,
                validate=False,
            )
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = self.arena.run_host_driver(args)
            self.assertEqual(rc, 0)
            ids_in_shard = [
                line.split()[2]
                for line in buf.getvalue().splitlines()
                if ". [" in line and len(line.split()) >= 3
            ]
            listed_union.extend(ids_in_shard)
        self.assertEqual(len(listed_union), len(self.core_specs))
        self.assertEqual(set(listed_union), {s.id for s in self.core_specs})


if __name__ == "__main__":
    unittest.main()
