"""Unit tests for pro_drill_builder, dual-side pro policy plumbing, and arena realism fixes."""

from __future__ import annotations

import gzip
import importlib.util
import json
import math
import sys
import tempfile
import unittest
from argparse import Namespace
from pathlib import Path
from types import SimpleNamespace as NS

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import micro_duels
import pro_drill_builder as pdb


def _load_arena():
    spec = importlib.util.spec_from_file_location(
        "arena_pro_realism_test", REPO / "tools" / "sc2-tactics-arena.py"
    )
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


ARENA = _load_arena()


def _unit_cmd(ability: int, *tags: int):
    cmd = NS(
        unit_tags=list(tags),
        ability_id=ability,
        queue_command=False,
        target_unit_tag=0,
        target_world_space_pos=NS(x=12.5, y=14.0),
    )
    raw = NS(HasField=lambda k: k == "unit_command", unit_command=cmd)
    return NS(HasField=lambda k: k == "action_raw", action_raw=raw)


class TestLeakageAndCompat(unittest.TestCase):
    def test_load_allowed_origins_refuses_test_and_excludes_reserved(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            splits_p = root / "splits.json"
            ec_p = root / "expansion_contacts.json"
            splits_p.write_text(
                json.dumps(
                    {
                        "a" * 64: "train",
                        "b" * 64: "train",
                        "c" * 64: "validation",
                        "d" * 64: "test",
                    }
                )
            )
            ec_p.write_text(
                json.dumps(
                    {"schema_version": 3, "scenarios": [{"id": "res-1", "origin_match_id": "b" * 64}]}
                )
            )
            with self.assertRaisesRegex(ValueError, "test"):
                pdb.load_allowed_origins(splits_p, ec_p, allowed_splits=("train", "test"))
            allowed, reserved = pdb.load_allowed_origins(splits_p, ec_p)
            self.assertEqual(reserved, {"b" * 64})
            self.assertEqual(set(allowed), {"a" * 64, "c" * 64})

            pdb.assert_no_leakage([{"id": "ok", "origin_match_id": "a" * 64}], splits_p, ec_p)
            with self.assertRaisesRegex(ValueError, "test origin"):
                pdb.assert_no_leakage([{"id": "bad-test", "origin_match_id": "d" * 64}], splits_p, ec_p)
            with self.assertRaisesRegex(ValueError, "reserved origin"):
                pdb.assert_no_leakage([{"id": "bad-res", "origin_match_id": "b" * 64}], splits_p, ec_p)
            with self.assertRaisesRegex(ValueError, "test origin"):
                pdb.assert_no_leakage(
                    [{"id": "bad-front", "fights": [{"source": {"origin_sha": "d" * 64}}]}],
                    splits_p,
                    ec_p,
                )

    def test_base75689_compat_tagging(self):
        clean = ARENA.classify_base75689_compat(
            {
                "p1_units": [["stalker", 6, -7.0, 0.0]],
                "p2_units": [["roach", 8, 7.0, 0.0], ["ravager", 2, 8.5, 0.0]],
                "p1_upgrades": ["Blink"],
                "p2_upgrades": ["GlialReconstitution"],
            }
        )
        self.assertTrue(clean["compatible"])
        self.assertEqual(clean["tier"], "clean")
        self.assertFalse(clean["quarantine_pro_imitation"])

        caveat = ARENA.classify_base75689_compat(
            {
                "p1_units": [["ghost", 4, -7.0, 0.0]],
                "p2_units": [["infestor", 2, 8.0, 0.0], ["brood-lord", 3, 9.0, 0.0]],
                "expected_abilities": [2714],
            }
        )
        self.assertTrue(caveat["compatible"])
        self.assertEqual(caveat["tier"], "caveat")
        self.assertFalse(caveat["quarantine_pro_imitation"])

        # Note #6 style Raven + Stasis Ward scenario must be quarantined.
        raven_sc = ARENA.classify_base75689_compat(
            {
                "p1_units": [["marine", 10, -7.0, 0.0], ["raven", 1, -8.5, 1.0]],
                "p2_units": [["stalker", 8, 7.0, 0.0]],
            }
        )
        self.assertFalse(raven_sc["compatible"])
        self.assertEqual(raven_sc["tier"], "incompatible")
        self.assertTrue(raven_sc["quarantine_pro_imitation"])

        shroud_sc = ARENA.classify_base75689_compat(
            {
                "p1_units": [["infestor", 2, -7.0, 0.0]],
                "p2_units": [["marine", 10, 7.0, 0.0]],
                "expected_abilities": [4111],
            }
        )
        self.assertFalse(shroud_sc["compatible"])
        self.assertTrue(shroud_sc["quarantine_pro_imitation"])


class TestDispersedGeometryAndArenaFixes(unittest.TestCase):
    def test_disperse_spawn_offsets_and_concave_separation(self):
        pts = ARENA.disperse_spawn_offsets(10, -7.5, 0.0, spacing=1.05)
        self.assertEqual(len(pts), 10)
        # All 10 points must be distinct and non-overlapping.
        for i in range(len(pts)):
            for j in range(i + 1, len(pts)):
                self.assertGreaterEqual(math.dist(pts[i], pts[j]), 0.8)

        p1 = pdb.build_concave_entries({"zealot": 4, "stalker": 6, "high-templar": 2}, side=1)
        p2 = pdb.build_concave_entries({"marauder": 4, "marine": 8, "medivac": 2}, side=2)
        self.assertEqual(len(p1), 12)
        self.assertEqual(len(p2), 14)
        self.assertTrue(all(row[1] == 1 for row in p1 + p2))
        lead_gap = pdb.min_frontline_gap(p1, p2)
        self.assertGreaterEqual(lead_gap, 7.0)
        self.assertLessEqual(lead_gap, 8.5)
        sep = pdb.centroid_separation(p1, p2)
        self.assertGreaterEqual(sep, 10.0)
        # Frontline zealots should spawn ahead of backline high-templar on side 1.
        zealot_x = sum(r[2] for r in p1 if r[0] == "zealot") / 4.0
        ht_x = sum(r[2] for r in p1 if r[0] == "high-templar") / 2.0
        self.assertGreater(zealot_x, ht_x)

        # Ranged-only roster must normalize to relative layer 0 for loop-0 sight contact.
        adepts = pdb.build_concave_entries({"adept": 3}, side=1)
        lings = pdb.build_concave_entries({"zergling": 9, "queen": 2}, side=2)
        self.assertGreaterEqual(pdb.min_frontline_gap(adepts, lings), 7.0)
        self.assertLessEqual(pdb.min_frontline_gap(adepts, lings), 8.5)

        # Mineral-line defenders clear TownHall 2.5-tile footprint while within loop-0 sight of raiders.
        defenders = pdb.build_mineral_line_entries({"queen": 2, "zergling": 10}, anchor_x=4.5, depth_dir=-1.0)
        raiders = pdb.build_mineral_line_entries({"reaper": 4}, anchor_x=12.2, depth_dir=1.0)
        self.assertTrue(all(row[2] >= 3.0 for row in defenders))
        self.assertGreaterEqual(pdb.min_frontline_gap(defenders, raiders), 7.0)
        self.assertLessEqual(pdb.min_frontline_gap(defenders, raiders), 8.5)

    def test_anchor_townhall_protection(self):
        base_kwargs = {
            "scoring_mode": "combat",
            "use_main_base": False,
            "use_p2_main_base": False,
            "allow_macro": False,
            "home_workers": False,
            "p1_starter_buildings": False,
            "breach_anchor": False,
        }
        open_scen = NS(**base_kwargs)
        self.assertTrue(ARENA.protect_anchor_townhalls(open_scen))
        for field, bad_val in (
            ("scoring_mode", "mineral-defense"),
            ("scoring_mode", "worker-runby"),
            ("scoring_mode", "non-combat"),
            ("use_main_base", True),
            ("use_p2_main_base", True),
            ("allow_macro", True),
            ("home_workers", True),
            ("p1_starter_buildings", True),
            ("breach_anchor", True),
        ):
            kw = dict(base_kwargs)
            kw[field] = bad_val
            self.assertFalse(ARENA.protect_anchor_townhalls(NS(**kw)), f"failed for {field}={bad_val}")

        class _FakeSetUnitValue:
            Life = 1
            Shields = 2

            def __init__(self, unit_value, value, unit_tag):
                self.unit_value = unit_value
                self.value = value
                self.unit_tag = unit_tag

        class _FakeDebugCmd:
            def __init__(self, unit_value):
                self.unit_value = unit_value

        fake_debug_pb2 = NS(DebugCommand=_FakeDebugCmd, DebugSetUnitValue=_FakeSetUnitValue)

        healthy_cc = NS(tag=9001, health=1500.0, health_max=1500.0, shield=0.0, shield_max=0.0)
        self.assertEqual(
            ARENA.anchor_townhall_heal_commands(open_scen, [healthy_cc], 9001, fake_debug_pb2),
            [],
        )

        damaged_nexus = NS(tag=9002, health=920.0, health_max=1000.0, shield=650.0, shield_max=1000.0)
        cmds = ARENA.anchor_townhall_heal_commands(open_scen, [damaged_nexus], 9002, fake_debug_pb2)
        self.assertEqual(len(cmds), 2)
        self.assertEqual(
            [(c.unit_value.unit_value, c.unit_value.value, c.unit_value.unit_tag) for c in cmds],
            [(1, 1000.0, 9002), (2, 1000.0, 9002)],
        )

        mineral_scen = NS(**{**base_kwargs, "scoring_mode": "mineral-defense", "use_main_base": True})
        self.assertEqual(
            ARENA.anchor_townhall_heal_commands(mineral_scen, [damaged_nexus], 9002, fake_debug_pb2),
            [],
        )

    def test_blind_test_integrity_and_peeked_exclusion(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            splits_p = root / "splits.json"
            ec_p = root / "ec.json"
            prior_dir = root / "prior_exam"
            prior_dir.mkdir()
            s_res = "a" * 64
            s_peek = "b" * 64
            s_virg = "c" * 64
            s_val = "d" * 64
            splits_p.write_text(json.dumps({s_res: "test", s_peek: "test", s_virg: "test", s_val: "validation"}))
            ec_p.write_text(json.dumps({"scenarios": [{"id": "r1", "origin_match_id": s_res}]}))
            # A copied splits.json inside prior_dir must NOT taint virgin test SHAs.
            (prior_dir / "splits.json").write_text(splits_p.read_text())
            (prior_dir / "exam.json").write_text(json.dumps({"used": [s_peek]}))

            virgin, peeked = pdb.load_virgin_test_origins(splits_p, ec_p, [prior_dir])
            self.assertEqual(peeked, {s_res, s_peek})
            self.assertEqual(virgin, {s_virg: "test"})

            good = [{"id": "ok", "origin_match_id": s_virg, "pro_origin_split": "test", "virgin_test_verified": True}]
            pdb.assert_blind_test_integrity(good, splits_p, peeked, dev_origins={s_val})
            with self.assertRaisesRegex(ValueError, "virgin violation"):
                pdb.assert_blind_test_integrity(
                    [{"id": "bad", "origin_match_id": s_peek, "pro_origin_split": "test", "virgin_test_verified": True}],
                    splits_p,
                    peeked,
                )
            with self.assertRaisesRegex(ValueError, "split violation"):
                pdb.assert_blind_test_integrity(
                    [{"id": "bad", "origin_match_id": s_val, "pro_origin_split": "test", "virgin_test_verified": True}],
                    splits_p,
                    peeked,
                )
            with self.assertRaisesRegex(ValueError, "dev overlap"):
                pdb.assert_blind_test_integrity(good, splits_p, peeked, dev_origins={s_virg})

    def test_stalemate_and_disengage_grace(self):
        legacy = NS(replay_origin=None, home_workers=False, expected_abilities=[], min_expected_casts=1)
        self.assertTrue(ARENA.quiet_stalemate(legacy, 200, 180, False))
        extended = NS(
            replay_origin=None,
            home_workers=False,
            expected_abilities=[],
            min_expected_casts=1,
            stalemate_no_damage_loops=336,
        )
        self.assertFalse(ARENA.quiet_stalemate(extended, 200, 180, False))
        self.assertTrue(ARENA.quiet_stalemate(extended, 400, 340, False))
        disabled = NS(
            replay_origin=None,
            home_workers=False,
            expected_abilities=[],
            min_expected_casts=1,
            stalemate_no_damage_loops=0,
        )
        self.assertFalse(ARENA.quiet_stalemate(disabled, 900, 900, False))

        def _run_offsite_steps(allow_disengage: bool, grace: int):
            spec = NS(
                fights=[({}, [("marine", 1, -7, 0)], [("marine", 1, 7, 0)])],
                home_workers=False,
                home_production=[],
                allow_macro=False,
                our_race="Terran",
                allow_disengage=allow_disengage,
                concede_grace_loops=grace,
                disperse_spawns=True,
            )
            site = ARENA.ArenaSite("open", 50.0, 50.0)
            cf = ARENA.ConcurrentFights(spec, [site])
            u1 = NS(tag=1, unit_type=48, alliance=1, pos=NS(x=43.0, y=50.0), health=45.0, shield=0.0, weapon_cooldown=0.0)
            u2 = NS(tag=2, unit_type=48, alliance=4, pos=NS(x=57.0, y=50.0), health=45.0, shield=0.0, weapon_cooldown=0.0)
            cf.start([u1], [u2], 100)
            # Move P1 unit 15 tiles away (kiting/disengaging), keep P2 at center.
            u1_far = NS(tag=1, unit_type=48, alliance=1, pos=NS(x=34.0, y=50.0), health=45.0, shield=0.0, weapon_cooldown=0.0)
            u2_mid = NS(tag=2, unit_type=48, alliance=4, pos=NS(x=50.0, y=50.0), health=45.0, shield=0.0, weapon_cooldown=0.0)
            obs1 = NS(game_loop=140, raw_data=NS(units=[u1_far, u2_mid], event=NS(dead_units=[])))
            cf.observe([u1_far], [u2_mid], obs1)
            res_early = cf.rows[0]["result"]
            obs2 = NS(game_loop=320, raw_data=NS(units=[u1_far, u2_mid], event=NS(dead_units=[])))
            cf.observe([u1_far], [u2_mid], obs2)
            res_late = cf.rows[0]["result"]
            return res_early, res_late

        # Legacy immediate concession:
        self.assertEqual(_run_offsite_steps(False, 0), ("loss", "loss"))
        # Grace window 168 loops: survives at +40, concedes at +220 (180 >= 168 off-site):
        self.assertEqual(_run_offsite_steps(False, 168), ("unresolved", "loss"))
        # Disengage allowed: stays unresolved for kiting/re-engagement:
        self.assertEqual(_run_offsite_steps(True, 0), ("unresolved", "unresolved"))

    def test_dual_side_pro_policy_mounts_env_and_p2_sent(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            w1 = root / "v2_p1.json"
            w2 = root / "v2_p2.json"
            w1.write_text('{"schema": 2, "side": 1}\n')
            w2.write_text('{"schema": 2, "side": 2}\n')

            ns = Namespace(
                p1_policy="pro-hybrid",
                p2_policy="pro-imitation",
                pro_weights=str(w1),
                p1_pro_weights="",
                p2_pro_weights=str(w2),
                p1_temperature="0.0",
                p2_temperature="0.75",
                p1_pro_seed="11",
                p2_pro_seed="22",
            )
            mounts, meta = ARENA.pro_policy_mounts(ns)
            self.assertIn(f"{w1.resolve()}:/pro-weights-p1/v2_p1.json:ro", mounts)
            self.assertIn(f"{w2.resolve()}:/pro-weights-p2/v2_p2.json:ro", mounts)
            self.assertIn("DRILL_P1_COMBAT_POLICY=pro-hybrid", mounts)
            self.assertIn("DRILL_P2_COMBAT_POLICY=pro-imitation", mounts)
            self.assertIn("DRILL_P2_PRO_TEMPERATURE=0.75", mounts)
            self.assertEqual(meta["p1_combat_policy"], "pro-hybrid")
            self.assertEqual(meta["p2_combat_policy"], "pro-imitation")

            # Verify container-side env mapping isolates P1 and P2 cleanly.
            container_env = {}
            for i in range(len(mounts) - 1):
                if mounts[i] == "-e" and "=" in mounts[i + 1]:
                    k, v = mounts[i + 1].split("=", 1)
                    container_env[k] = v
            base = {"MOTHMAN_COMBAT_POLICY": "stale", "KEEP": "1"}
            env1 = ARENA.apply_pro_policy_env(base, "p1", container_env)
            env2 = ARENA.apply_pro_policy_env(base, "p2", container_env)
            self.assertEqual(env1["MOTHMAN_COMBAT_POLICY"], "pro-hybrid")
            self.assertEqual(env1["MOTHMAN_PRO_WEIGHTS"], "/pro-weights-p1/v2_p1.json")
            self.assertEqual(env1["MOTHMAN_PRO_SEED"], "11")
            self.assertEqual(env2["MOTHMAN_COMBAT_POLICY"], "pro-imitation")
            self.assertEqual(env2["MOTHMAN_PRO_WEIGHTS"], "/pro-weights-p2/v2_p2.json")
            self.assertEqual(env2["MOTHMAN_PRO_TEMPERATURE"], "0.75")
            self.assertEqual(env2["MOTHMAN_PRO_SEED"], "22")
            self.assertNotIn("MOTHMAN_PRO_LOG_PATH", env1)
            self.assertNotIn("MOTHMAN_PRO_LOG_PATH", env2)

            # Opt-in --log-pro-trajectories mounts writable log dir and maps per-side MOTHMAN_PRO_LOG_PATH.
            traj_dir = root / "case-traj"
            ns_log = Namespace(
                **vars(ns),
                log_pro_trajectories=True,
                pro_traj_dir=str(traj_dir),
            )
            log_mounts, log_meta = ARENA.pro_policy_mounts(ns_log)
            self.assertIn(f"{traj_dir.resolve()}:/out-pro-traj:rw", log_mounts)
            self.assertIn("DRILL_P1_PRO_LOG_PATH=/out-pro-traj/p1_pro_traj.jsonl", log_mounts)
            self.assertIn("DRILL_P2_PRO_LOG_PATH=/out-pro-traj/p2_pro_traj.jsonl", log_mounts)
            self.assertEqual(log_meta["p1_pro_traj_path"], str(traj_dir.resolve() / "p1_pro_traj.jsonl"))
            self.assertEqual(log_meta["p2_pro_traj_path"], str(traj_dir.resolve() / "p2_pro_traj.jsonl"))
            log_env = {}
            for i in range(len(log_mounts) - 1):
                if log_mounts[i] == "-e" and "=" in log_mounts[i + 1]:
                    k, v = log_mounts[i + 1].split("=", 1)
                    log_env[k] = v
            self.assertEqual(
                ARENA.apply_pro_policy_env({}, "p1", log_env)["MOTHMAN_PRO_LOG_PATH"],
                "/out-pro-traj/p1_pro_traj.jsonl",
            )
            self.assertEqual(
                ARENA.apply_pro_policy_env({}, "p2", log_env)["MOTHMAN_PRO_LOG_PATH"],
                "/out-pro-traj/p2_pro_traj.jsonl",
            )

            # Verify DuelInputs writes p2_sent.json alongside sent.json without breaking sent.json.
            capture = ARENA.DuelInputs(root / "dual.SC2Replay")
            for kind in ("game_info", "data", "observation"):
                capture.record(
                    NS(
                        HasField=lambda k, target=kind: k == target,
                        data=NS(units=[1]),
                        observation=NS(observation=NS(game_loop=4)),
                    ),
                    b"pb",
                )
            capture.receipt([_unit_cmd(23, 101)], [1])
            capture.receipt_p2(4, [_unit_cmd(16, 202, 203)], [1])
            out_name = capture.finish(b"replay", "Terran", {"id": "dual-case", "start_loop": 4}, False)
            out_root = root / out_name
            game = json.loads((out_root / "contacts.json").read_text())["games"][0]
            p1_sent = json.loads((out_root / game["mid"] / "sent.json").read_text())
            p2_sent = json.loads((out_root / game["mid"] / "p2_sent.json").read_text())
            self.assertEqual(p1_sent["4"][0]["units"], [101])
            self.assertEqual(p2_sent["4"][0]["units"], [202, 203])

    def test_micro_duels_propagates_dual_policy_flags_and_case_map(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            arena_dir = root / "arena"
            rival_dir = root / "rival"
            for ad in (arena_dir, rival_dir):
                profiles = []
                for race in ("P", "T"):
                    name = f"Mothman-{race}"
                    folder = ad / "bots" / name
                    folder.mkdir(parents=True)
                    (folder / name).write_text('#!/bin/sh\nexec ./matchplay "$@"\n')
                    profiles.append(
                        {"name": name, "race": race, "entrypoint": name, "type": "cpplinux"}
                    )
                micro_duels.write_json(ad / "bots" / "roster.json", profiles)
            weights = root / "pro_combat_v2.json"
            weights.write_text("{}\n")
            (root / "MapA.SC2Map").touch()
            (root / "MapB.SC2Map").touch()
            runner = root / "runner.py"
            runner.touch()
            case = {
                "id": "pro-v2-pvt-test",
                "our_race": "Protoss",
                "enemy_race": "Terran",
                "duel_seed": 4242,
                "map": "MapB.SC2Map",
            }
            args = Namespace(
                mode="live",
                output=root / "out",
                seed=None,
                two_base_release_loop=None,
                map="MapA.SC2Map",
                maps_dir=root,
                repo_dir=root,
                runner=runner,
                cases=root / "cases.json",
                arena=arena_dir,
                rival_arena=rival_dir,
                profile_suffix="",
                rival_profile_suffix="",
                start_from=None,
                name=[],
                jobs=1,
                dry_run=True,
                p1_policy="pro-hybrid",
                p2_policy="pro-imitation",
                pro_weights=weights,
                p1_pro_weights=None,
                p2_pro_weights=None,
                p1_temperature=0.0,
                p2_temperature=0.75,
                p1_pro_seed=10,
                p2_pro_seed=20,
            )
            _, _, _, cmd = micro_duels.prepare_case(
                args, case, micro_duels.load_roster(arena_dir), micro_duels.load_roster(rival_dir)
            )
            self.assertEqual(cmd[cmd.index("--map") + 1], "MapB.SC2Map")
            self.assertEqual(cmd[cmd.index("--duel-seed") + 1], "4242")
            self.assertEqual(cmd[cmd.index("--p1-policy") + 1], "pro-hybrid")
            self.assertEqual(cmd[cmd.index("--p2-policy") + 1], "pro-imitation")
            self.assertEqual(cmd[cmd.index("--pro-weights") + 1], str(weights))
            self.assertEqual(cmd[cmd.index("--p2-temperature") + 1], "0.75")
            self.assertEqual(cmd[cmd.index("--p2-pro-seed") + 1], "20")
            self.assertNotIn("--log-pro-trajectories", cmd)

            args_log = Namespace(**vars(args), log_pro_trajectories=True)
            target_log, _, _, cmd_log = micro_duels.prepare_case(
                args_log, case, micro_duels.load_roster(arena_dir), micro_duels.load_roster(rival_dir)
            )
            self.assertIn("--log-pro-trajectories", cmd_log)
            self.assertEqual(cmd_log[cmd_log.index("--pro-traj-dir") + 1], str(target_log))

    def test_multifront_concave_footprint_clearance(self):
        # Verify 3-layer 12-unit multifront concave avoids row/layer collisions and fits tight clearance.
        p1 = pdb.build_concave_entries(
            {"marauder": 2, "marine": 7, "ghost": 3},
            side=1,
            base_x=3.95,
            layer_step=1.10,
            row_step=0.95,
            spacing=0.90,
            min_front_x=3.75,
            max_radius=11.0,
            max_per_row=8,
        )
        p2 = pdb.build_concave_entries(
            {"zealot": 3, "stalker": 6, "high-templar": 3},
            side=2,
            base_x=3.95,
            layer_step=1.10,
            row_step=0.95,
            spacing=0.90,
            min_front_x=3.75,
            max_radius=11.0,
            max_per_row=8,
        )
        self.assertGreaterEqual(pdb.min_frontline_gap(p1, p2), 7.5)
        self.assertLessEqual(pdb.min_frontline_gap(p1, p2), 8.2)
        for group in (p1, p2):
            self.assertTrue(all(abs(e[2]) <= 6.5 and abs(e[3]) <= 3.5 for e in group))
            for i in range(len(group)):
                for j in range(i + 1, len(group)):
                    d = math.hypot(group[i][2] - group[j][2], group[i][3] - group[j][3])
                    self.assertGreaterEqual(d, 0.85, f"crowded pair {group[i]} vs {group[j]}: {d:.2f}")

        # Verify fight_sites checks 1-tile padded footprint around fractional concave offsets (e.g. dx=-7.25).
        class _CliffTerrain:
            w = 160
            h = 160

            def near_start(self, x, y, min_dist=26):
                return False

            def is_pathable(self, x, y, margin=10):
                # Block x <= 28 so candidate site (36, 66) passes [-7..+7] (x=29..43)
                # but fails padded footprint at dx=-7.25 (floor(-8.25)=-9, x=27..28).
                return margin <= x <= self.w - margin and margin <= y <= self.h - margin and x > 28

        formations = [
            ({"formation": "concave"}, [("ghost", 1, -7.25, 0.0)], [("stalker", 1, 3.95, 0.0)]),
            ({"formation": "concave"}, [("ghost", 1, -7.25, 0.0)], [("stalker", 1, 3.95, 0.0)]),
        ]
        sites = ARENA.fight_sites(_CliffTerrain(), 2, formations=formations)
        self.assertEqual(len(sites), 2)
        for site in sites:
            self.assertGreaterEqual(site.cx - 9, 29, f"site {site} too close to cliff at x<=28")

    def test_carrier_excluded_from_multifront_and_mirror_capped(self):
        self.assertIn("carrier", pdb.CONCURRENT_DISALLOWED_UNITS)
        f1 = {
            "sha": "e" * 64,
            "split": "train",
            "loop": 12000,
            "own": {"marine": 8, "marauder": 4},
            "enemy": {"stalker": 6, "carrier": 2, "high-templar": 2},
            "abilities": ["Stimpack"],
        }
        f2 = {
            "sha": "e" * 64,
            "split": "train",
            "loop": 12240,
            "own": {"marine": 6, "marauder": 4},
            "enemy": {"stalker": 10, "zealot": 2},
            "abilities": [],
        }
        sc = pdb._make_multifront_scenario(
            "TvP",
            [f1, f2],
            "e" * 64,
            "train",
            "TestMap",
            "AcropolisAIE.SC2Map",
            ARENA,
        )
        for front in sc["fights"]:
            all_names = {u for u, *_ in front["p1_units"] + front["p2_units"]}
            self.assertNotIn("carrier", all_names)

        # Single-front Carrier mirror stays capped <= 18/side (<= 36 total debug create cmds).
        mirror_contact = {
            "sha": "f" * 64,
            "split": "train",
            "side": 1,
            "match": "PvP",
            "our_race": "Protoss",
            "enemy_race": "Protoss",
            "map_replay": "TestMap",
            "loop": 14000,
            "own": {"carrier": 4, "stalker": 20},
            "enemy": {"carrier": 4, "stalker": 20},
            "abilities": [],
        }
        sc_mirror = pdb._make_concave_scenario(mirror_contact, "AcropolisAIE.SC2Map", ARENA)
        self.assertLessEqual(len(sc_mirror["p1_units"]) + len(sc_mirror["p2_units"]), 36)

    def test_compute_symmetric_blind_quotas_balances_p1_and_p2_races(self):
        quotas = pdb.compute_symmetric_blind_quotas(
            {"PvP": 30, "PvT": 36, "TvP": 36, "TvZ": 3, "ZvT": 3, "PvZ": 1, "ZvP": 1, "TvT": 0, "ZvZ": 0},
            target_count=20,
        )
        self.assertEqual(sum(quotas.values()), 20)
        self.assertEqual(quotas["PvT"], quotas["TvP"])
        self.assertEqual(quotas["PvZ"], quotas["ZvP"])
        self.assertEqual(quotas["TvZ"], quotas["ZvT"])
        self.assertEqual(quotas["TvZ"], 1)
        self.assertEqual(quotas["PvZ"], 0)

    def test_train_only_integrity_guard(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            splits_p = root / "splits.json"
            ec_p = root / "ec.json"
            s_tr = "a" * 64
            s_res = "b" * 64
            s_val = "c" * 64
            s_tst = "d" * 64
            splits_p.write_text(json.dumps({s_tr: "train", s_res: "train", s_val: "validation", s_tst: "test"}))
            ec_p.write_text(json.dumps({"scenarios": [{"id": "res", "origin_match_id": s_res}]}))

            pdb.assert_train_only_integrity(
                [{"id": "ok", "origin_match_id": s_tr, "pro_origin_split": "train"}],
                splits_p,
                ec_p,
            )
            for label, sha in (("validation", s_val), ("test", s_tst), ("reserved", s_res)):
                with self.assertRaisesRegex(ValueError, "leakage"):
                    pdb.assert_train_only_integrity(
                        [{"id": f"bad-{label}", "origin_match_id": sha, "pro_origin_split": "train"}],
                        splits_p,
                        ec_p,
                    )


class TestGeneratedSuitesAndSyntheticBuild(unittest.TestCase):
    def test_synthetic_end_to_end_extraction_and_film_suite(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            maps_dir = root / "maps"
            maps_dir.mkdir()
            for idx in range(4):
                (maps_dir / f"TestMap{idx}.SC2Map").touch()

            film = pdb.build_film_room_repro_suite(maps_dir)
            self.assertGreaterEqual(len(film["scenarios"]), 6)
            film_path = root / "film.json"
            film_path.write_text(json.dumps(film))
            self.assertEqual(pdb.validate_catalog_file(film_path), [])
            for sc in film["scenarios"]:
                self.assertFalse(sc["base75689_compat"]["quarantine_pro_imitation"])
                self.assertTrue(sc["disperse_spawns"])
                if sc.get("fights"):
                    for f in sc["fights"]:
                        gap = pdb.min_frontline_gap(f["p1_units"], f["p2_units"])
                        self.assertGreaterEqual(gap, 7.0)
                        self.assertLessEqual(gap, 8.5)
                        self.assertGreaterEqual(pdb.centroid_separation(f["p1_units"], f["p2_units"]), 8.0)
                        self.assertTrue(all(row[1] == 1 for row in f["p1_units"] + f["p2_units"]))
                else:
                    gap = pdb.min_frontline_gap(sc["p1_units"], sc["p2_units"])
                    self.assertGreaterEqual(gap, 7.0)
                    self.assertLessEqual(gap, 8.5)
                    self.assertGreaterEqual(pdb.centroid_separation(sc["p1_units"], sc["p2_units"]), 7.5)
                    for row in sc["p1_units"] + sc["p2_units"]:
                        if row[0] not in ("scv", "probe", "drone"):
                            self.assertLess(row[1], 4)

            # Synthetic mini orders.gz verifying exclusion of test/incompat and extraction of clean contact.
            splits_p = root / "splits.json"
            ec_p = root / "ec.json"
            battles_p = root / "battles.json"
            orders_p = root / "orders.gz"
            sha_ok = "1" * 64
            sha_test = "2" * 64
            splits_p.write_text(json.dumps({sha_ok: "validation", sha_test: "test"}))
            ec_p.write_text(json.dumps({"schema_version": 3, "scenarios": []}))
            battles_p.write_text(json.dumps([]))

            def _game(sha: str):
                units = {}
                positions = []
                for i in range(8):
                    units[str(100 + i)] = [1, 1000, "Marine", 50.0 + i * 0.5, 50.0, 4100 if i < 2 else None, []]
                    positions.append([4080, 100 + i, 50.0 + i * 0.5, 50.0])
                for i in range(6):
                    units[str(200 + i)] = [2, 1000, "Stalker", 60.0 + i * 0.5, 50.0, 4120 if i < 2 else None, []]
                    positions.append([4080, 200 + i, 60.0 + i * 0.5, 50.0])
                return {"sha": sha, "sides": [[1, "TvP", "validation", 8000], [2, "PvT", "validation", 8000]], "units": units, "positions": positions, "orders": []}

            with gzip.open(orders_p, "wt") as f:
                f.write(json.dumps(_game(sha_ok)) + "\n")
                f.write(json.dumps(_game(sha_test)) + "\n")

            allowed, _ = pdb.load_allowed_origins(splits_p, ec_p)
            single, _ = pdb.extract_pro_contacts(battles_p, orders_p, allowed)
            self.assertIn("TvP", single)
            self.assertIn("PvT", single)
            self.assertTrue(all(c["sha"] == sha_ok for c in single["TvP"] + single["PvT"]))

    def test_generated_runtime_suites_if_present(self):
        runtime = Path("/home/sjaconette/sc2-local-arena/eval-loop/runtime")
        study = runtime / "checks/pro-combat-v2-20261227"
        splits_p = runtime / "checks/foundation-1801/combat/army/splits.json"
        drills_v21 = study / "drills-v2.1"
        dev_p = drills_v21 / "pro-authentic-dev.json"
        film_p = drills_v21 / "film-room-repro.json"
        blind_p = drills_v21 / "pro-authentic-test-blind.json"
        if not (dev_p.is_file() and film_p.is_file() and blind_p.is_file() and splits_p.is_file()):
            self.skipTest("Generated v2.1 runtime drill suites not present in this environment")

        for path in (dev_p, film_p, blind_p):
            self.assertEqual(pdb.validate_catalog_file(path), [], f"validation failed: {path}")

        dev = json.loads(dev_p.read_text(encoding="utf-8"))
        film = json.loads(film_p.read_text(encoding="utf-8"))
        blind = json.loads(blind_p.read_text(encoding="utf-8"))

        pdb.assert_no_leakage(dev["scenarios"], splits_p)
        exclude_paths = [
            runtime / "checks/unlock-1514",
            runtime / "checks/line-1705",
            runtime / "checks/foundation-1801/review",
            runtime / "checks/foundation-1801/combat/test.json",
        ]
        peeked = pdb.load_peeked_test_origins(splits_p, pdb.DEFAULT_EXPANSION_CONTACTS, exclude_paths)
        dev_origins = pdb._collect_scenario_origins(dev["scenarios"])
        pdb.assert_blind_test_integrity(blind["scenarios"], splits_p, peeked, dev_origins=dev_origins)

        self.assertEqual(len(dev["scenarios"]), 27)
        self.assertEqual(len(film["scenarios"]), 6)
        self.assertGreaterEqual(len(blind["scenarios"]), 18)
        self.assertLessEqual(len(blind["scenarios"]), 27)
        matchups = {f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in dev["scenarios"]}
        self.assertEqual(matchups, set(pdb.MATCHUPS))
        maps_used = {s["map"] for s in dev["scenarios"]}
        self.assertGreaterEqual(len(maps_used), 4)

        for sc in dev["scenarios"] + film["scenarios"] + blind["scenarios"]:
            self.assertFalse(sc["base75689_compat"]["quarantine_pro_imitation"])
            if sc.get("fights"):
                for f in sc["fights"]:
                    gap = pdb.min_frontline_gap(f["p1_units"], f["p2_units"])
                    self.assertGreaterEqual(gap, 7.0, f"{sc['id']} front gap {gap}")
                    self.assertLessEqual(gap, 8.5, f"{sc['id']} front gap {gap}")
                    self.assertTrue(all(row[1] == 1 for row in f["p1_units"] + f["p2_units"]))
            else:
                gap = pdb.min_frontline_gap(sc["p1_units"], sc["p2_units"])
                self.assertGreaterEqual(gap, 7.0, f"{sc['id']} gap {gap}")
                self.assertLessEqual(gap, 8.5, f"{sc['id']} gap {gap}")
                for row in sc["p1_units"] + sc["p2_units"]:
                    if row[0] not in ("scv", "probe", "drone"):
                        self.assertLess(row[1], 4, f"{sc['id']} stacked combat entry {row}")

        train_p = runtime / "checks/pro-combat-v2.2-stage2/drills/pro-authentic-train.json"
        if train_p.is_file():
            self.assertEqual(pdb.validate_catalog_file(train_p), [], f"validation failed: {train_p}")
            train_doc = json.loads(train_p.read_text(encoding="utf-8"))
            train_scens = train_doc["scenarios"]
            pdb.assert_train_only_integrity(train_scens, splits_p)
            self.assertEqual(len(train_scens), 90)
            self.assertEqual(len({s["id"] for s in train_scens}), 90)
            self.assertEqual(
                {f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in train_scens},
                set(pdb.MATCHUPS),
            )
            train_origins = pdb._collect_scenario_origins(train_scens)
            self.assertEqual(train_origins & dev_origins, set())
            for sc in train_scens:
                self.assertFalse(sc["base75689_compat"]["quarantine_pro_imitation"])
                if sc.get("fights"):
                    for f in sc["fights"]:
                        gap = pdb.min_frontline_gap(f["p1_units"], f["p2_units"])
                        self.assertGreaterEqual(gap, 7.0, f"{sc['id']} front gap {gap}")
                        self.assertLessEqual(gap, 8.5, f"{sc['id']} front gap {gap}")
                        self.assertTrue(all(row[1] == 1 for row in f["p1_units"] + f["p2_units"]))
                else:
                    gap = pdb.min_frontline_gap(sc["p1_units"], sc["p2_units"])
                    self.assertGreaterEqual(gap, 7.0, f"{sc['id']} gap {gap}")
                    self.assertLessEqual(gap, 8.5, f"{sc['id']} gap {gap}")
                    for row in sc["p1_units"] + sc["p2_units"]:
                        if row[0] not in ("scv", "probe", "drone"):
                            self.assertLess(row[1], 4, f"{sc['id']} stacked combat entry {row}")

        blind_v2_p = runtime / "checks/pro-combat-v2.2-stage2/drills/pro-authentic-test-blind-v2.json"
        if blind_v2_p.is_file():
            self.assertEqual(pdb.validate_catalog_file(blind_v2_p), [], f"validation failed: {blind_v2_p}")
            blind_v2 = json.loads(blind_v2_p.read_text(encoding="utf-8"))
            v2_scens = blind_v2["scenarios"]
            peeked_v2 = pdb.load_peeked_test_origins(
                splits_p, pdb.DEFAULT_EXPANSION_CONTACTS, [*exclude_paths, blind_p]
            )
            pdb.assert_blind_test_integrity(v2_scens, splits_p, peeked_v2, dev_origins=dev_origins)
            blind_v1_origins = pdb._collect_scenario_origins(blind["scenarios"])
            blind_v2_origins = pdb._collect_scenario_origins(v2_scens)
            self.assertEqual(blind_v1_origins & blind_v2_origins, set())
            self.assertGreaterEqual(len(v2_scens), 18)
            for sc in v2_scens:
                self.assertFalse(sc["base75689_compat"]["quarantine_pro_imitation"])
                if sc.get("fights"):
                    for f in sc["fights"]:
                        all_names = {u for u, *_ in f["p1_units"] + f["p2_units"]}
                        self.assertNotIn("carrier", all_names)
                        gap = pdb.min_frontline_gap(f["p1_units"], f["p2_units"])
                        self.assertGreaterEqual(gap, 7.0, f"{sc['id']} front gap {gap}")
                        self.assertLessEqual(gap, 8.5, f"{sc['id']} front gap {gap}")
                        self.assertTrue(all(row[1] == 1 for row in f["p1_units"] + f["p2_units"]))
                else:
                    gap = pdb.min_frontline_gap(sc["p1_units"], sc["p2_units"])
                    self.assertGreaterEqual(gap, 7.0, f"{sc['id']} gap {gap}")
                    self.assertLessEqual(gap, 8.5, f"{sc['id']} gap {gap}")
                    for row in sc["p1_units"] + sc["p2_units"]:
                        if row[0] not in ("scv", "probe", "drone"):
                            self.assertLess(row[1], 4, f"{sc['id']} stacked combat entry {row}")

        train90_p = runtime / "checks/pro-combat-v2.3/drills/pro-authentic-train-90.json"
        if train90_p.is_file():
            self.assertEqual(pdb.validate_catalog_file(train90_p), [], f"validation failed: {train90_p}")
            t90_scens = json.loads(train90_p.read_text(encoding="utf-8"))["scenarios"]
            pdb.assert_train_only_integrity(t90_scens, splits_p)
            self.assertEqual(len(t90_scens), 90)
            self.assertEqual(len({s["id"] for s in t90_scens}), 90)
            self.assertEqual(
                {f"{s['our_race'][0]}v{s['enemy_race'][0]}" for s in t90_scens},
                set(pdb.MATCHUPS),
            )
            self.assertEqual(pdb._collect_scenario_origins(t90_scens) & dev_origins, set())
            for sc in t90_scens:
                self.assertFalse(sc["base75689_compat"]["quarantine_pro_imitation"])
                if sc.get("fights"):
                    for f in sc["fights"]:
                        all_names = {u for u, *_ in f["p1_units"] + f["p2_units"]}
                        self.assertNotIn("carrier", all_names)
                        gap = pdb.min_frontline_gap(f["p1_units"], f["p2_units"])
                        self.assertGreaterEqual(gap, 7.0, f"{sc['id']} front gap {gap}")
                        self.assertLessEqual(gap, 8.5, f"{sc['id']} front gap {gap}")
                        self.assertTrue(all(row[1] == 1 for row in f["p1_units"] + f["p2_units"]))
                else:
                    gap = pdb.min_frontline_gap(sc["p1_units"], sc["p2_units"])
                    self.assertGreaterEqual(gap, 7.0, f"{sc['id']} gap {gap}")
                    self.assertLessEqual(gap, 8.5, f"{sc['id']} gap {gap}")

        blind_v3_p = runtime / "checks/pro-combat-v2.3/drills/pro-authentic-test-blind-v3.json"
        if blind_v3_p.is_file() and blind_v2_p.is_file():
            self.assertEqual(pdb.validate_catalog_file(blind_v3_p), [], f"validation failed: {blind_v3_p}")
            v3_scens = json.loads(blind_v3_p.read_text(encoding="utf-8"))["scenarios"]
            peeked_v3 = pdb.load_peeked_test_origins(
                splits_p, pdb.DEFAULT_EXPANSION_CONTACTS, [*exclude_paths, blind_p, blind_v2_p]
            )
            pdb.assert_blind_test_integrity(v3_scens, splits_p, peeked_v3, dev_origins=dev_origins)
            v1_o = pdb._collect_scenario_origins(blind["scenarios"])
            v2_o = pdb._collect_scenario_origins(json.loads(blind_v2_p.read_text(encoding="utf-8"))["scenarios"])
            v3_o = pdb._collect_scenario_origins(v3_scens)
            self.assertEqual(v3_o & (v1_o | v2_o | dev_origins), set())
            self.assertGreaterEqual(len(v3_scens), 18)
            p1_races = sorted(s["our_race"] for s in v3_scens)
            p2_races = sorted(s["enemy_race"] for s in v3_scens)
            self.assertEqual(p1_races, p2_races, "blind-v3 must be P1/P2 race-symmetric")
            for sc in v3_scens:
                self.assertFalse(sc["base75689_compat"]["quarantine_pro_imitation"])
                if sc.get("fights"):
                    for f in sc["fights"]:
                        all_names = {u for u, *_ in f["p1_units"] + f["p2_units"]}
                        self.assertNotIn("carrier", all_names)
                        gap = pdb.min_frontline_gap(f["p1_units"], f["p2_units"])
                        self.assertGreaterEqual(gap, 7.0, f"{sc['id']} front gap {gap}")
                        self.assertLessEqual(gap, 8.5, f"{sc['id']} front gap {gap}")
                        self.assertTrue(all(row[1] == 1 for row in f["p1_units"] + f["p2_units"]))
                else:
                    gap = pdb.min_frontline_gap(sc["p1_units"], sc["p2_units"])
                    self.assertGreaterEqual(gap, 7.0, f"{sc['id']} gap {gap}")
                    self.assertLessEqual(gap, 8.5, f"{sc['id']} gap {gap}")

        legacy30_p = runtime / "checks/pro-combat-v2.4/drills/legacy-excluded-30.json"
        if legacy30_p.is_file():
            self.assertEqual(pdb.validate_catalog_file(legacy30_p), [], f"validation failed: {legacy30_p}")
            leg_doc = json.loads(legacy30_p.read_text(encoding="utf-8"))
            leg_scens = leg_doc["scenarios"]
            self.assertEqual(len(leg_scens), 30)
            self.assertEqual(len({s["id"] for s in leg_scens}), 30)
            singles = [s for s in leg_scens if len(s.get("fights") or []) <= 1]
            multis = [s for s in leg_scens if len(s.get("fights") or []) >= 2]
            self.assertEqual(len(singles), 10)
            self.assertEqual(len(multis), 20)
            self.assertEqual(
                {nf: sum(1 for s in multis if len(s["fights"]) == nf) for nf in (2, 3, 4, 5)},
                {2: 5, 3: 5, 4: 5, 5: 5},
            )
            splits_map = json.loads(splits_p.read_text(encoding="utf-8"))
            reserved_set = pdb.load_reserved_origins()
            for sc in leg_scens:
                self.assertFalse(sc["base75689_compat"]["quarantine_pro_imitation"])
                self.assertEqual(sc.get("scoring_mode", "combat"), "combat")
                for sha in pdb._collect_scenario_origins([sc]):
                    self.assertNotEqual(splits_map.get(sha), "test")
                    self.assertNotIn(sha, reserved_set)
                for f in sc.get("fights") or []:
                    self.assertNotIn("carrier", {u for u, *_ in f["p1_units"] + f["p2_units"]})

        blind_v4_p = runtime / "checks/pro-combat-v2.4/drills/pro-authentic-test-blind-v4.json"
        if blind_v4_p.is_file() and blind_v3_p.is_file() and blind_v2_p.is_file():
            self.assertEqual(pdb.validate_catalog_file(blind_v4_p), [], f"validation failed: {blind_v4_p}")
            v4_scens = json.loads(blind_v4_p.read_text(encoding="utf-8"))["scenarios"]
            peeked_v4 = pdb.load_peeked_test_origins(
                splits_p, pdb.DEFAULT_EXPANSION_CONTACTS, [*exclude_paths, blind_p, blind_v2_p, blind_v3_p]
            )
            pdb.assert_blind_test_integrity(v4_scens, splits_p, peeked_v4, dev_origins=dev_origins)
            v1_o = pdb._collect_scenario_origins(blind["scenarios"])
            v2_o = pdb._collect_scenario_origins(json.loads(blind_v2_p.read_text(encoding="utf-8"))["scenarios"])
            v3_o = pdb._collect_scenario_origins(json.loads(blind_v3_p.read_text(encoding="utf-8"))["scenarios"])
            v4_o = pdb._collect_scenario_origins(v4_scens)
            self.assertEqual(v4_o & (v1_o | v2_o | v3_o | dev_origins), set())
            self.assertGreaterEqual(len(v4_scens), 16)
            self.assertEqual(sorted(s["our_race"] for s in v4_scens), sorted(s["enemy_race"] for s in v4_scens))
            for sc in v4_scens:
                self.assertFalse(sc["base75689_compat"]["quarantine_pro_imitation"])
                if sc.get("fights"):
                    for f in sc["fights"]:
                        self.assertNotIn("carrier", {u for u, *_ in f["p1_units"] + f["p2_units"]})
                        gap = pdb.min_frontline_gap(f["p1_units"], f["p2_units"])
                        self.assertGreaterEqual(gap, 7.0, f"{sc['id']} front gap {gap}")
                        self.assertLessEqual(gap, 8.5, f"{sc['id']} front gap {gap}")
                        self.assertTrue(all(row[1] == 1 for row in f["p1_units"] + f["p2_units"]))
                else:
                    gap = pdb.min_frontline_gap(sc["p1_units"], sc["p2_units"])
                    self.assertGreaterEqual(gap, 7.0, f"{sc['id']} gap {gap}")
                    self.assertLessEqual(gap, 8.5, f"{sc['id']} gap {gap}")


if __name__ == "__main__":
    unittest.main()
