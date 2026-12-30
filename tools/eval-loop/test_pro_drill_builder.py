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
        nc_open_kw = dict(base_kwargs, scoring_mode="non-combat")
        self.assertTrue(ARENA.protect_anchor_townhalls(NS(**nc_open_kw)))
        for field, bad_val in (
            ("scoring_mode", "mineral-defense"),
            ("scoring_mode", "worker-runby"),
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
        self.assertFalse(ARENA.protect_anchor_townhalls(NS(**dict(nc_open_kw, use_main_base=True))))
        self.assertFalse(ARENA.protect_anchor_townhalls(NS(**dict(nc_open_kw, use_p2_main_base=True))))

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

        def _make_cf(allow_disengage: bool, grace: int):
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
            return cf

        def _obs_step(cf, game_loop: int, p1_x: float, p2_x: float, p1_hp: float = 45.0, p2_hp: float = 45.0):
            u1 = NS(tag=1, unit_type=48, alliance=1, pos=NS(x=p1_x, y=50.0), health=p1_hp, shield=0.0, weapon_cooldown=0.0)
            u2 = NS(tag=2, unit_type=48, alliance=4, pos=NS(x=p2_x, y=50.0), health=p2_hp, shield=0.0, weapon_cooldown=0.0)
            obs = NS(game_loop=game_loop, raw_data=NS(units=[u1, u2], event=NS(dead_units=[])))
            cf.observe([u1], [u2], obs)
            return cf.rows[0]["result"], cf.rows[0].get("reason")

        def _run_offsite_steps(allow_disengage: bool, grace: int):
            cf = _make_cf(allow_disengage, grace)
            # Move P1 unit 16 tiles away (kiting/disengaging), keep P2 at center.
            res_early, _ = _obs_step(cf, 140, 34.0, 50.0)
            res_mid, _ = _obs_step(cf, 308, 34.0, 50.0)
            res_late, reason_late = _obs_step(cf, 480, 34.0, 50.0)
            return res_early, res_mid, res_late, reason_late

        # Legacy immediate concession:
        self.assertEqual(_run_offsite_steps(False, 0)[:3], ("loss", "loss", "loss"))
        # Grace window 168 loops: survives at +40, concedes at +208 (168 >= 168 off-site):
        self.assertEqual(_run_offsite_steps(False, 168), ("unresolved", "loss", "loss", "position conceded"))
        # D8 allow_disengage=True (grace=168 -> limit=max(2*168, 336)=336):
        # short 168-loop kiting survives, while 340 >= 336 continuous quiet off-site concedes cleanly:
        self.assertEqual(_run_offsite_steps(True, 168), ("unresolved", "unresolved", "loss", "position abandoned"))
        # D8 allow_disengage=True with grace=0 still enforces the 336-loop floor:
        self.assertEqual(_run_offsite_steps(True, 0), ("unresolved", "unresolved", "loss", "position abandoned"))

        # D8 grace scaling: grace=200 -> disengage_concede_loops = max(400, 336) = 400:
        cf_scaled = _make_cf(True, 200)
        self.assertEqual(_obs_step(cf_scaled, 140, 34.0, 50.0)[0], "unresolved")
        self.assertEqual(_obs_step(cf_scaled, 500, 34.0, 50.0)[0], "unresolved")  # 360 < 400
        self.assertEqual(_obs_step(cf_scaled, 540, 34.0, 50.0), ("loss", "position abandoned"))  # 400 >= 400

        # D8 active off-site kiting duel (trading damage while off-site) never trips abandonment,
        # and concedes only after 336 continuous quiet loops following the last hit:
        cf_kite = _make_cf(True, 168)
        self.assertEqual(_obs_step(cf_kite, 140, 34.0, 50.0, 45.0, 45.0)[0], "unresolved")
        self.assertEqual(_obs_step(cf_kite, 340, 34.0, 50.0, 45.0, 39.0)[0], "unresolved")  # hit resets timer to 240
        self.assertEqual(_obs_step(cf_kite, 540, 34.0, 50.0, 45.0, 39.0)[0], "unresolved")  # 200 < 336 since last hit
        self.assertEqual(_obs_step(cf_kite, 680, 34.0, 50.0, 45.0, 39.0), ("loss", "position abandoned"))  # 340 >= 336

        # D8 symmetric P2 permanent abandonment under allow_disengage=True awards win:
        cf_p2 = _make_cf(True, 168)
        self.assertEqual(_obs_step(cf_p2, 140, 50.0, 66.0)[0], "unresolved")
        self.assertEqual(_obs_step(cf_p2, 308, 50.0, 66.0)[0], "unresolved")  # 168 < 336
        self.assertEqual(_obs_step(cf_p2, 480, 50.0, 66.0), ("win", "enemy position abandoned"))  # 340 >= 336

    def test_extract_bot_policy_telemetry_startup_marker(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "bot.log"
            log.write_text(
                "booting matchplay\n"
                '2026-12-28 INFO [SCBOT_POLICY] {"resolved_combat_policy": "pro-hybrid", "pro_weights_sha256": "0312d380abcdef"} trailing\n'
                "normal tick\n",
                encoding="utf-8",
            )
            tel = ARENA.extract_bot_policy_telemetry(log)
            self.assertEqual(tel.get("resolved_combat_policy"), "pro-hybrid")
            self.assertEqual(tel.get("pro_weights_sha256"), "0312d380abcdef")

            log_default = Path(tmp) / "bot_def.log"
            log_default.write_text(
                '[SCBOT_POLICY] {"resolved_combat_policy": "default", "pro_weights_sha256": null}\n',
                encoding="utf-8",
            )
            tel_def = ARENA.extract_bot_policy_telemetry(log_default)
            self.assertEqual(tel_def.get("resolved_combat_policy"), "default")
            self.assertNotIn("pro_weights_sha256", tel_def)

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

        r5_suites = runtime / "checks/pro-combat-v2.5/suites"
        for sname in ("film-repro-v2.5.json", "dev27-v2.5.json", "worker-rush-v2.5.json", "noncombat-v2.5.json"):
            sp = r5_suites / sname
            if sp.is_file():
                self.assertEqual(pdb.validate_catalog_file(sp), [], f"validation failed: {sp}")
                sdoc = json.loads(sp.read_text(encoding="utf-8"))
                self.assertEqual(
                    pdb.lint_suite_construct_validity(sdoc["scenarios"]),
                    [],
                    f"construct lint failed: {sp}",
                )
                if sname == "dev27-v2.5.json":
                    pdb.assert_no_leakage(sdoc["scenarios"], splits_p)
                    self.assertEqual(len(sdoc["scenarios"]), 27)


class TestV25ConstructLinterAndHarnessFixes(unittest.TestCase):
    def test_preflight_construct_validity_linter_catches_all_defects(self):
        # 1. Zero detection vs burrowed Lurkers
        no_det = {
            "id": "bad-no-det",
            "scoring_mode": "combat",
            "p1_units": [["zealot", 8, -4.0, 0.0]],
            "p2_units": [["lurker-mp-burrowed", 2, 4.0, 0.0]],
        }
        self.assertTrue(any("0 P1 detection" in e for e in pdb.lint_scenario_construct_validity(no_det)))

        # 2. >30% AA-only dead weight vs 0 air
        aa_dead = {
            "id": "bad-aa",
            "scoring_mode": "combat",
            "p1_units": [["corruptor", 9, -4.0, 0.0], ["roach", 4, -5.0, 0.0]],
            "p2_units": [["archon", 5, 4.0, 0.0], ["zealot", 4, 5.0, 0.0]],
        }
        self.assertTrue(any("AA-only" in e for e in pdb.lint_scenario_construct_validity(aa_dead)))

        # 3. >35% unarmed utility value
        unarmed = {
            "id": "bad-unarmed",
            "scoring_mode": "mineral-defense",
            "p1_units": [["drone", 14, -3.2, 0.0], ["zergling", 4, 4.0, 0.0], ["overseer", 2, 3.0, 0.0]],
            "p2_units": [["marine", 6, 10.0, 0.0]],
        }
        self.assertTrue(any("unarmed" in e for e in pdb.lint_scenario_construct_validity(unarmed)))

        # 4. Per-front imbalance outside [0.75, 1.35]
        rigged_mf = {
            "id": "bad-mf",
            "scoring_mode": "combat",
            "fights": [
                {"p1_units": [["zealot", 4, -4.0, 0.0]], "p2_units": [["zealot", 8, 4.0, 0.0]]},
                {"p1_units": [["stalker", 4, -4.0, 0.0]], "p2_units": [["stalker", 4, 4.0, 0.0]]},
            ],
        }
        self.assertTrue(any("outside [0.75, 1.35]" in e for e in pdb.lint_scenario_construct_validity(rigged_mf)))

        # 5. Late-game >2500 army mislabeled worker-runby
        big_runby = {
            "id": "bad-runby",
            "scoring_mode": "worker-runby",
            "p1_units": [["tempest", 6, 10.0, 0.0]],
            "p2_units": [["drone", 14, -3.2, 0.0], ["corruptor", 6, 4.0, 0.0]],
        }
        self.assertTrue(any("> 2500" in e for e in pdb.lint_scenario_construct_validity(big_runby)))

        # 6. Pure worker rush outside 7.8t sight
        far_wr = {
            "id": "bad-wr-gap",
            "scoring_mode": "mineral-defense",
            "p1_units": [["probe", 16, -3.2, 0.0]],
            "p2_units": [["probe", 15, 6.2, 0.0]],
            "patterns": ["worker-rush-combat"],
        }
        self.assertTrue(any("> 7.8t sight" in e for e in pdb.lint_scenario_construct_validity(far_wr)))

        # 7. Non-combat missing require_active_orders
        nc_no_act = {
            "id": "bad-nc",
            "scoring_mode": "non-combat",
            "non_combat_objective": "repair-hold",
            "non_combat_params": {"pass_score_min": 65.0},
            "p1_units": [["planetary-fortress", 1, -4.5, 0.0], ["scv", 12, -7.2, 0.0]],
            "p2_units": [["zergling", 28, 5.5, 0.0]],
        }
        self.assertTrue(any("require_active_orders" in e for e in pdb.lint_scenario_construct_validity(nc_no_act)))

    def test_symmetric_multifront_verdict_and_larva_purge(self):
        # 4:1 blowout with 1 unresolved front must award P1 Win (fronts_trade), not Draw.
        rep_blowout = {
            "valid": True,
            "all_won": False,
            "fights": [
                {"result": "win"},
                {"result": "win"},
                {"result": "unresolved"},
            ],
        }
        self.assertEqual(
            ARENA.evaluate_multifront_verdict(rep_blowout, "P1", "P2", p1_lost=500.0, p2_lost=2100.0),
            ("P1", "fronts_trade"),
        )
        # Rigged-front P1 positive net trade (+1050) despite 1 win / 1 loss -> P1 Win (fronts_trade).
        rep_split = {
            "valid": True,
            "all_won": False,
            "fights": [{"result": "win"}, {"result": "loss"}],
        }
        self.assertEqual(
            ARENA.evaluate_multifront_verdict(rep_split, "P1", "P2", p1_lost=1700.0, p2_lost=2750.0),
            ("P1", "fronts_trade"),
        )
        # Invalid setup always Draw.
        self.assertEqual(
            ARENA.evaluate_multifront_verdict({"valid": False, "fights": [{"result": "win"}]}, "P1", "P2", 0.0, 900.0),
            ("Draw", "invalid_setup"),
        )

        # Anchor Hatchery Larva purge fires only on pure open combat drills.
        class _FakeKillUnit:
            def __init__(self, tag):
                self.tag = list(tag)

        class _FakeDebugCmd:
            def __init__(self, unit_value=None, kill_unit=None):
                self.unit_value = unit_value
                self.kill_unit = kill_unit

        fake_pb2 = NS(DebugCommand=_FakeDebugCmd, DebugKillUnit=_FakeKillUnit)
        open_sc = NS(
            scoring_mode="combat",
            use_main_base=False,
            use_p2_main_base=False,
            allow_macro=False,
            home_workers=False,
            p1_starter_buildings=False,
            breach_anchor=False,
        )
        larva = NS(tag=555, unit_type=151, alliance=1, health=25.0, health_max=25.0, shield=0.0, shield_max=0.0)
        hatch = NS(tag=9001, unit_type=86, alliance=1, health=1500.0, health_max=1500.0, shield=0.0, shield_max=0.0)
        cmds = ARENA.anchor_townhall_heal_commands(open_sc, [hatch, larva], 9001, fake_pb2)
        self.assertEqual(len(cmds), 1)
        self.assertEqual(cmds[0].kill_unit.tag, [555])

    def test_fight_sites_avoids_mineral_resource_blockers_and_per_front_positioning(self):
        class _MineralTerrain:
            w, h = 160, 160
            resource_blockers = ((80.0, 80.0),)

            def near_start(self, x, y, min_dist=26):
                return False

            def is_pathable(self, x, y, margin=10):
                return margin <= x < self.w - margin and margin <= y < self.h - margin

            def near_resource_blocker(self, x, y, min_dist=8.0):
                return any(math.hypot(x - rx, y - ry) < min_dist for rx, ry in self.resource_blockers)

        sites = ARENA.fight_sites(_MineralTerrain(), 2)
        for s in sites:
            self.assertGreaterEqual(math.hypot(s.cx - 80.0, s.cy - 80.0), 10.5)

        # Multi-front positioning splits fronts instead of pooling corners into an 84t concave.
        s1 = ARENA.ArenaSite("open", 30.0, 30.0)
        s2 = ARENA.ArenaSite("open", 120.0, 120.0)
        p1u = [
            NS(unit_type=48, pos=NS(x=26.0, y=28.0), weapon_cooldown=0.0, orders=[]),
            NS(unit_type=48, pos=NS(x=26.0, y=32.0), weapon_cooldown=0.0, orders=[]),
            NS(unit_type=48, pos=NS(x=116.0, y=118.0), weapon_cooldown=0.0, orders=[]),
            NS(unit_type=48, pos=NS(x=116.0, y=122.0), weapon_cooldown=0.0, orders=[]),
        ]
        p2u = [
            NS(unit_type=48, pos=NS(x=34.0, y=30.0), weapon_cooldown=0.0, orders=[]),
            NS(unit_type=48, pos=NS(x=124.0, y=120.0), weapon_cooldown=0.0, orders=[]),
        ]
        samples = ARENA.compute_multifront_positioning_frame_metrics(p1u, p2u, [s1, s2])
        self.assertEqual(len(samples), 2)
        agg = ARENA.aggregate_positioning_metrics(samples)
        self.assertAlmostEqual(agg["concave_arc_width"], 4.0, places=1)

    def test_v25_noncombat_rubrics_repair_scout_cleanup_and_hygiene_gate(self):
        # 1. repair-hold MUST FAIL if SCVs flee with 0 repair orders even when PF wins KO!
        sc_rep = NS(
            non_combat_objective="repair-hold",
            non_combat_params={"target_clear_val": 900.0, "pass_score_min": 65.0, "require_active_orders": True},
            max_loops=960,
        )
        nc_flee = {
            "repair_struct_tags": {1},
            "repair_struct_start_hp": 1500.0,
            "repair_struct_end_hp": 1400.0,
            "repair_struct_alive": 1,
            "repair_scv_start": 12,
            "repair_scv_alive": 12,
            "repair_active_ticks": 0,
            "repair_damaged_ticks": 20,
        }
        passed_flee, _, m_flee, _ = ARENA.evaluate_non_combat_objective(
            sc_rep, {"nc": nc_flee, "ability_accepted": {"16": 29}, "ability_rejected": {}}, 320, 0.0, 1225.0
        )
        self.assertFalse(passed_flee)
        self.assertEqual(m_flee["repair_cmds"], 0)

        # repair-hold PASSES with active SCV repair commands + uptime.
        nc_rep_ok = dict(nc_flee, repair_active_ticks=15)
        passed_ok, score_ok, m_ok, _ = ARENA.evaluate_non_combat_objective(
            sc_rep, {"nc": nc_rep_ok, "ability_accepted": {"316": 6}, "ability_rejected": {}}, 320, 0.0, 1225.0
        )
        self.assertTrue(passed_ok)
        self.assertGreaterEqual(score_ok, 90.0)
        self.assertTrue(m_ok["pro_hygiene"]["hygiene_ok"])

        # 2. support-survival scout-evade (Note #8): fails on suicide attack, passes on safe vision evasion.
        sc_scout = NS(
            non_combat_objective="support-survival",
            non_combat_params={"variant": "scout-evade", "pass_score_min": 70.0, "require_active_orders": True},
            max_loops=560,
        )
        nc_scout = {
            "support_tags": {10},
            "support_alive": {10},
            "support_opponents": 4,
            "support_vision_ticks": 40,
            "support_safe_ticks": 50,
            "support_total_ticks": 60,
            "support_suicide_attacks": 0,
        }
        p_ok, s_ok, _, _ = ARENA.evaluate_non_combat_objective(
            sc_scout, {"nc": nc_scout, "ability_accepted": {"16": 12}, "ability_rejected": {}}, 560, 0.0, 0.0
        )
        self.assertTrue(p_ok)
        self.assertGreaterEqual(s_ok, 90.0)
        p_suic, _, _, _ = ARENA.evaluate_non_combat_objective(
            sc_scout,
            {"nc": dict(nc_scout, support_suicide_attacks=2), "ability_accepted": {"16": 12, "23": 2}, "ability_rejected": {}},
            560,
            0.0,
            0.0,
        )
        self.assertFalse(p_suic)

        # 3. building-cleanup passes when all floating structures destroyed cleanly.
        sc_clean = NS(
            non_combat_objective="building-cleanup",
            non_combat_params={"max_clear_sec": 35.0, "pass_score_min": 70.0, "require_active_orders": True},
            max_loops=960,
        )
        nc_clean = {
            "float_start_tags": {20, 21},
            "float_destroyed_cnt": 2,
            "float_clear_loop": 224,
            "ground_stall_ticks": 0,
            "cleanup_total_ticks": 56,
        }
        p_cl, s_cl, _, _ = ARENA.evaluate_non_combat_objective(
            sc_clean, {"nc": nc_clean, "ability_accepted": {"23": 8}, "ability_rejected": {}}, 224, 0.0, 450.0
        )
        self.assertTrue(p_cl)
        self.assertGreaterEqual(s_cl, 90.0)

        # 4. Universal active-orders gate blocks 0-cmd free passes on mining-priority.
        sc_mine = NS(
            non_combat_objective="mining-priority",
            non_combat_params={"target_minerals": 500.0, "pass_score_min": 75.0, "require_active_orders": True},
            max_loops=960,
        )
        nc_mine = {"start_minerals": 0.0, "cur_minerals": 600.0, "total_patch_ticks": 100, "close_patch_ticks": 70, "idle_worker_loops": 0, "worker_bounces": 0}
        p_zero, _, m_zero, _ = ARENA.evaluate_non_combat_objective(
            sc_mine, {"nc": nc_mine, "ability_accepted": {}, "ability_rejected": {}}, 960, 0.0, 0.0
        )
        self.assertFalse(p_zero)
        self.assertFalse(m_zero["pro_hygiene"]["active_ok"])

    def test_d1_field_deaths_use_last_recent_sample_not_birth_position(self):
        # D1 repro: 4 Stalkers born at (20,20) vs 4 Roaches born at (180,180) fighting and dying at (100,100).
        units = {
            "1": [1, 1000, "Nexus", 20.0, 20.0, None, []],
            "2": [2, 1000, "Hatchery", 180.0, 180.0, None, []],
        }
        positions = []
        for i in range(4):
            units[str(100 + i)] = [1, 1500, "Stalker", 20.0, 20.0, 4080 if i < 2 else None, []]
            positions.append([4000, 100 + i, 98.0 + i * 0.5, 100.0])
        for i in range(4):
            units[str(200 + i)] = [2, 1500, "Roach", 180.0, 180.0, 4090 if i < 2 else None, []]
            positions.append([4000, 200 + i, 102.0 + i * 0.5, 100.0])

        single: dict[str, list] = {"PvZ": [], "ZvP": []}
        multi: dict[str, list] = {"PvZ": [], "ZvP": []}
        pdb._extract_contacts_from_game(
            "a" * 64, "validation", {1: "PvZ", 2: "ZvP"}, "TestMap", "5.0",
            units, positions, [], {}, single, multi,
        )
        self.assertEqual(len(single["PvZ"]), 1)
        c = single["PvZ"][0]
        self.assertEqual(c["loc"], "Field")
        self.assertAlmostEqual(c["xy"][0], 100.8, delta=3.0)
        self.assertAlmostEqual(c["xy"][1], 100.0, delta=3.0)
        self.assertEqual(c["own"], {"stalker": 4})
        self.assertEqual(c["enemy"], {"roach": 4})

        # A death with NO sample within 224 loops must NOT fall back to birth position.
        stale_positions = [
            [3500, 100, 98.0, 100.0],
            [3500, 101, 98.5, 100.0],
            [3500, 200, 102.0, 100.0],
            [3500, 201, 102.5, 100.0],
            [4000, 102, 99.0, 100.0],
            [4000, 103, 99.5, 100.0],
            [4000, 202, 103.0, 100.0],
            [4000, 203, 103.5, 100.0],
        ]
        single_stale: dict[str, list] = {"PvZ": [], "ZvP": []}
        multi_stale: dict[str, list] = {"PvZ": [], "ZvP": []}
        pdb._extract_contacts_from_game(
            "b" * 64, "validation", {1: "PvZ", 2: "ZvP"}, "TestMap", "5.0",
            units, stale_positions, [], {}, single_stale, multi_stale,
        )
        self.assertEqual(single_stale["PvZ"], [])

    def test_d2_unsampled_units_excluded_and_high_missing_rate_rejected(self):
        # D2 repro: 8 unsampled Zealots born near Nexus (30,30) must NOT pollute a fight near (30,30).
        units = {"1": [1, 1000, "Nexus", 30.0, 30.0, None, []]}
        positions = []
        # 4 sampled Stalkers vs 4 sampled Roaches fighting near (35,30)
        for i in range(4):
            units[str(100 + i)] = [1, 1200, "Stalker", 30.0, 30.0, 4080 if i < 2 else None, []]
            positions.append([4000, 100 + i, 33.0 + i * 0.5, 30.0])
        for i in range(4):
            units[str(200 + i)] = [2, 1200, "Roach", 170.0, 170.0, 4090 if i < 2 else None, []]
            positions.append([4000, 200 + i, 37.0 + i * 0.5, 30.0])
        # 8 unsampled Zealots born at Nexus (30,30) with ZERO position samples!
        for i in range(8):
            units[str(300 + i)] = [1, 1200, "Zealot", 30.0, 30.0, None, []]

        # With default max_missing_pos_frac=0.35 (8/16 = 50% missing), contact is rejected cleanly.
        single_strict: dict[str, list] = {"PvZ": [], "ZvP": []}
        multi_strict: dict[str, list] = {"PvZ": [], "ZvP": []}
        pdb._extract_contacts_from_game(
            "c" * 64, "validation", {1: "PvZ", 2: "ZvP"}, "TestMap", "5.0",
            units, positions, [], {}, single_strict, multi_strict,
        )
        self.assertEqual(single_strict["PvZ"], [])

        # Even when allowing missing units through, unsampled Zealots MUST NOT appear in roster & count is recorded.
        single_lenient: dict[str, list] = {"PvZ": [], "ZvP": []}
        multi_lenient: dict[str, list] = {"PvZ": [], "ZvP": []}
        pdb._extract_contacts_from_game(
            "c" * 64, "validation", {1: "PvZ", 2: "ZvP"}, "TestMap", "5.0",
            units, positions, [], {}, single_lenient, multi_lenient,
            max_missing_pos_frac=0.60,
        )
        self.assertEqual(len(single_lenient["PvZ"]), 1)
        c = single_lenient["PvZ"][0]
        self.assertNotIn("zealot", c["own"])
        self.assertEqual(c["own"], {"stalker": 4})
        self.assertEqual(c["missing_position_count"], 8)

    def test_d4_shared_ability_aliases_and_missing_actor_guards(self):
        # Missing roster checks: Phoenix for Graviton Beam, Sentry for Guardian Shield, Reaper for KD8 Charge.
        self.assertEqual(
            pdb._expected_abilities_from_names(
                ["Graviton Beam", "Guardian Shield", "KD8 Charge"],
                {"stalker": 6, "marine": 4},
                arena_mod=ARENA,
            ),
            [],
        )
        self.assertEqual(
            pdb._expected_abilities_from_names(
                ["Graviton Beam", "Guardian Shield"],
                {"phoenix": 2, "sentry": 1},
                arena_mod=ARENA,
            ),
            [173, 76],
        )
        self.assertEqual(
            pdb._expected_abilities_from_names(
                ["KD8 Charge"],
                {"reaper": 3},
                arena_mod=ARENA,
            ),
            [2588],
        )
        # Canonical alias matching in evaluate_spell_verification: Blink 1442<->3687, Stim 3675<->380/253, Transfuse 1664<->288.
        self.assertEqual(ARENA.evaluate_spell_verification([1442], 1, {"3687": 2}), (True, False))
        self.assertEqual(ARENA.evaluate_spell_verification([3687], 1, {"1442": 1}), (True, False))
        self.assertEqual(ARENA.evaluate_spell_verification([3675], 1, {"380": 1}), (True, False))
        self.assertEqual(ARENA.evaluate_spell_verification([3675], 1, {"253": 1}), (True, False))
        self.assertEqual(ARENA.evaluate_spell_verification([1664], 1, {"288": 1}), (True, False))

    def test_d5_symmetric_ko_unarmed_only_verdict(self):
        sc = NS(patterns=[])
        # P1 left unarmed while ahead 1.20x -> cancels P2's KO -> Draw (points threshold is 1.25x).
        self.assertEqual(
            ARENA.evaluate_combat_verdict(sc, "P1", "P2", trade=1.20, p1_lost=1000.0, p2_lost=1200.0, end_reason="ko_unarmed_only", ko_winner_side=2),
            ("Draw", "draw"),
        )
        # Swapped sides: P2 left unarmed while ahead by same margin (trade=1/1.20=0.833 <= 1/1.05) -> cancels P1's KO -> Draw.
        self.assertEqual(
            ARENA.evaluate_combat_verdict(sc, "P1", "P2", trade=1000.0 / 1200.0, p1_lost=1200.0, p2_lost=1000.0, end_reason="ko_unarmed_only", ko_winner_side=1),
            ("Draw", "draw"),
        )
        # Swapped sides at >= 1.25x margin: symmetric points win!
        self.assertEqual(
            ARENA.evaluate_combat_verdict(sc, "P1", "P2", trade=1.30, p1_lost=1000.0, p2_lost=1300.0, end_reason="ko_unarmed_only", ko_winner_side=2),
            ("P1", "points"),
        )
        self.assertEqual(
            ARENA.evaluate_combat_verdict(sc, "P1", "P2", trade=1000.0 / 1300.0, p1_lost=1300.0, p2_lost=1000.0, end_reason="ko_unarmed_only", ko_winner_side=1),
            ("P2", "points"),
        )

    def test_d7_bot_policy_telemetry_extraction_and_cli_policy_flag(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "bot.log"
            log.write_text(
                'startup ok\n'
                '{"resolved_combat_policy":"pro-hybrid","pro_weights_sha256":"abcd1234"}\n',
                encoding="utf-8",
            )
            tel = ARENA.extract_bot_policy_telemetry(log)
            self.assertEqual(tel["resolved_combat_policy"], "pro-hybrid")
            self.assertEqual(tel["pro_weights_sha256"], "abcd1234")


class TestFortifiedAndOutnumberedDrills(unittest.TestCase):
    def _base_sc(self, sid: str, **overrides):
        sc = {
            "id": sid,
            "our_race": "Protoss",
            "enemy_race": "Terran",
            "scoring_mode": "combat",
            "allow_disengage": True,
            "p1_units": [["stalker", 1, -3.9, 0.0], ["stalker", 1, -3.9, 1.1], ["stalker", 1, -3.9, -1.1]],
            "p2_units": [["marine", 1, 5.6, 0.0], ["marine", 1, 5.6, 1.1], ["marine", 1, 5.6, -1.1]],
            "patterns": ["pro-authentic", "fortified-line"],
        }
        sc.update(overrides)
        return sc

    def test_fortified_and_outnumbered_linter_invariants(self):
        # 1. Valid pre-loaded Bunker passes.
        ok_bunk = self._base_sc(
            "fort-bunker-ok",
            p2_loaded_transports=[{"transport": "bunker", "dx": 3.8, "dy": 0.0, "cargo": [["marine", 4]]}],
        )
        self.assertEqual(pdb.lint_scenario_construct_validity(ok_bunk, arena_mod=ARENA), [])

        # 2. Raw unloaded Bunker in p2_units MUST fail.
        bad_bunk = self._base_sc(
            "fort-bunker-raw",
            p2_units=[["bunker", 1, 3.8, 0.0], ["marine", 4, 5.6, 0.0]],
        )
        errs = pdb.lint_scenario_construct_validity(bad_bunk, arena_mod=ARENA)
        self.assertTrue(any("raw unloaded bunker" in e for e in errs), errs)

        # 3. Photon Cannon + Shield Battery WITH Pylon passes; WITHOUT Pylon fails.
        ok_can = self._base_sc(
            "fort-cannon-ok",
            enemy_race="Protoss",
            p2_units=[
                ["photon-cannon", 1, 4.0, 0.0],
                ["shield-battery", 1, 5.4, 0.0],
                ["pylon", 1, 6.6, 0.0],
                ["stalker", 2, 5.6, 1.5],
            ],
        )
        self.assertEqual(pdb.lint_scenario_construct_validity(ok_can, arena_mod=ARENA), [])
        bad_can = dict(ok_can, id="fort-cannon-unpowered", p2_units=[u for u in ok_can["p2_units"] if u[0] != "pylon"])
        errs = pdb.lint_scenario_construct_validity(bad_can, arena_mod=ARENA)
        self.assertTrue(any("missing powering pylon" in e for e in errs), errs)

        # 4. Spine Crawler WITH creep-tumor-burrowed passes; WITHOUT creep fails.
        ok_spine = self._base_sc(
            "fort-spine-ok",
            enemy_race="Zerg",
            p2_units=[
                ["spine-crawler", 1, 4.2, 0.0],
                ["creep-tumor-burrowed", 1, 4.8, 0.0],
                ["roach", 4, 5.6, 0.0],
            ],
        )
        self.assertEqual(pdb.lint_scenario_construct_validity(ok_spine, arena_mod=ARENA), [])
        bad_spine = dict(
            ok_spine,
            id="fort-spine-nocreep",
            p2_units=[u for u in ok_spine["p2_units"] if u[0] != "creep-tumor-burrowed"],
        )
        errs = pdb.lint_scenario_construct_validity(bad_spine, arena_mod=ARENA)
        self.assertTrue(any("missing creep-tumor-burrowed" in e for e in errs), errs)

        # 5. Planetary Fortress passes cleanly.
        ok_pf = self._base_sc(
            "fort-pf-ok",
            our_race="Zerg",
            p1_units=[["ravager", 3, -3.9, 0.0], ["roach", 2, -5.0, 0.0]],
            p2_units=[["planetary-fortress", 1, 4.6, 0.0], ["marauder", 1, 6.0, 0.0]],
        )
        self.assertEqual(pdb.lint_scenario_construct_validity(ok_pf, arena_mod=ARENA), [])

        # 6. Outnumbered-disengage: valid 0.35x passes; missing allow_disengage or balanced 1.0x fails.
        ok_out = self._base_sc(
            "outnum-ok",
            our_race="Zerg",
            enemy_race="Zerg",
            p1_units=[["roach", 4, -3.9, 0.0]],
            p2_units=[["roach", 10, 4.0, 0.0]],
            patterns=["pro-authentic", "disengage-allowed", "outnumbered-disengage"],
        )
        self.assertEqual(pdb.lint_scenario_construct_validity(ok_out, arena_mod=ARENA), [])
        bad_out_nodis = dict(ok_out, id="outnum-nodis", allow_disengage=False)
        errs = pdb.lint_scenario_construct_validity(bad_out_nodis, arena_mod=ARENA)
        self.assertTrue(any("allow_disengage=True" in e for e in errs), errs)
        bad_out_even = dict(ok_out, id="outnum-even", p2_units=[["roach", 4, 4.0, 0.0]])
        errs = pdb.lint_scenario_construct_validity(bad_out_even, arena_mod=ARENA)
        self.assertTrue(any("outnumbered-disengage ratio" in e for e in errs), errs)

        # 7. Standard balanced combat drill still enforces strict [0.75, 1.35] ratio.
        bad_bal = self._base_sc(
            "std-unbalanced",
            our_race="Zerg",
            enemy_race="Zerg",
            p1_units=[["roach", 4, -3.9, 0.0]],
            p2_units=[["roach", 10, 4.0, 0.0]],
            patterns=["pro-authentic"],
        )
        errs = pdb.lint_scenario_construct_validity(bad_bal, arena_mod=ARENA)
        self.assertTrue(any("combat value ratio" in e for e in errs), errs)

    def test_fortified_suite_split_isolation_and_no_test_leakage(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            maps_dir = root / "maps"
            maps_dir.mkdir()
            (maps_dir / "AcropolisAIE.SC2Map").write_bytes(b"")
            sha_tr = "1" * 64
            sha_va = "2" * 64
            sha_te = "3" * 64
            sha_re = "4" * 64

            splits_p = root / "splits.json"
            splits_p.write_text(
                json.dumps({sha_tr: "train", sha_va: "validation", sha_te: "test", sha_re: "train"})
            )
            ec_p = root / "ec.json"
            ec_p.write_text(json.dumps({"scenarios": [{"id": "res", "origin_match_id": sha_re}]}))
            battles_p = root / "battles.json"
            battles_p.write_text(json.dumps([]))

            def _make_game(sha: str):
                units = {
                    "10": [2, 2000, "PlanetaryFortress", 100.0, 100.0, None, []],
                    "11": [2, 2000, "Marauder", 102.0, 100.0, 6200, []],
                    "12": [2, 2000, "Marine", 102.0, 101.0, 6210, []],
                }
                positions = [
                    [5760, 11, 102.0, 100.0],
                    [5760, 12, 102.0, 101.0],
                    [6000, 11, 102.0, 100.0],
                    [6000, 12, 102.0, 101.0],
                ]
                for i in range(6):
                    uid = str(100 + i)
                    units[uid] = [1, 2000, "Roach", 20.0, 20.0, 6220 if i < 2 else None, []]
                    positions.append([6000, 100 + i, 96.0 + i * 0.4, 100.0])
                return {
                    "sha": sha,
                    "sides": [[1, "ZvT"], [2, "TvZ"]],
                    "units": units,
                    "positions": positions,
                }

            orders_p = root / "orders.gz"
            with gzip.open(orders_p, "wt", encoding="utf-8") as fh:
                for sha in (sha_tr, sha_va, sha_te, sha_re):
                    fh.write(json.dumps(_make_game(sha)) + "\n")

            tr_suite = pdb.build_fortified_disengage_suite(
                battles_p, orders_p, splits_p, maps_dir, ec_p, split="train"
            )
            va_suite = pdb.build_fortified_disengage_suite(
                battles_p, orders_p, splits_p, maps_dir, ec_p, split="validation"
            )
            tr_shas = {s["origin_match_id"] for s in tr_suite["scenarios"]}
            va_shas = {s["origin_match_id"] for s in va_suite["scenarios"]}
            self.assertEqual(tr_shas, {sha_tr})
            self.assertEqual(va_shas, {sha_va})
            self.assertTrue(tr_shas.isdisjoint(va_shas))
            self.assertNotIn(sha_te, tr_shas | va_shas)
            self.assertNotIn(sha_re, tr_shas | va_shas)
            with self.assertRaisesRegex(ValueError, "Disallowed split"):
                pdb.build_fortified_disengage_suite(
                    battles_p, orders_p, splits_p, maps_dir, ec_p, split="test"
                )

    def test_detect_dev_v28_suite_balanced_and_construct_valid(self):
        with tempfile.TemporaryDirectory() as tmp:
            maps_dir = Path(tmp) / "maps"
            maps_dir.mkdir()
            (maps_dir / "AcropolisAIE.SC2Map").write_bytes(b"")
            suite = pdb.build_detect_dev_v28_suite(maps_dir)
            scens = suite["scenarios"]
            self.assertEqual(len(scens), 12)
            by_race = {"Protoss": 0, "Terran": 0, "Zerg": 0}
            for s in scens:
                by_race[s["our_race"]] += 1
                self.assertNotIn("origin_match_id", s)
                self.assertTrue(s["base75689_compat"]["compatible"])
            self.assertEqual(by_race, {"Protoss": 4, "Terran": 4, "Zerg": 4})
            self.assertEqual(pdb.lint_suite_construct_validity(scens, arena_mod=ARENA), [])
            cat_p = Path(tmp) / "detect-dev-v2.8.json"
            cat_p.write_text(json.dumps(suite), encoding="utf-8")
            self.assertEqual(pdb.validate_catalog_file(cat_p), [])

    def test_ops_dev_v29_suite_and_endgame_ladder_config(self):
        with tempfile.TemporaryDirectory() as tmp:
            maps_dir = Path(tmp) / "maps"
            maps_dir.mkdir()
            (maps_dir / "AcropolisAIE.SC2Map").write_bytes(b"")
            suite = pdb.build_ops_dev_v29_suite(maps_dir)
            scens = suite["scenarios"]
            self.assertEqual(len(scens), 12)
            by_race = {"Protoss": 0, "Terran": 0, "Zerg": 0}
            for s in scens:
                by_race[s["our_race"]] += 1
                self.assertNotIn("origin_match_id", s)
                self.assertTrue(s["base75689_compat"]["compatible"])
                self.assertIn(s["base75689_compat"]["tier"], ("clean", "caveat"))
                self.assertFalse(s["base75689_compat"]["quarantine_pro_imitation"])
            self.assertEqual(by_race, {"Protoss": 4, "Terran": 4, "Zerg": 4})
            self.assertEqual(pdb.lint_suite_construct_validity(scens, arena_mod=ARENA), [])
            cat_p = Path(tmp) / "ops-dev-v2.9.json"
            cat_p.write_text(json.dumps(suite), encoding="utf-8")
            self.assertEqual(pdb.validate_catalog_file(cat_p), [])

        eg = pdb.build_endgame_ladder_v29_config()
        self.assertEqual(eg["max_game_loops"], 33600)
        self.assertEqual(len(eg["matches"]), 6)
        bots = [m["bot"] for m in eg["matches"]]
        self.assertEqual(bots.count("Mothman-P"), 2)
        self.assertEqual(bots.count("Mothman-T"), 2)
        self.assertEqual(bots.count("Mothman-Z"), 2)

    def test_defend_cliffs_v29_suite_balanced_and_construct_valid(self):
        with tempfile.TemporaryDirectory() as tmp:
            maps_dir = Path(tmp) / "maps"
            maps_dir.mkdir()
            (maps_dir / "AcropolisAIE.SC2Map").write_bytes(b"")
            suite = pdb.build_defend_cliffs_v29_suite(maps_dir)
            scens = suite["scenarios"]
            self.assertEqual(len(scens), 12)
            self.assertEqual(len(suite["cliffs_covered"]), 12)
            by_race = {"Protoss": 0, "Terran": 0, "Zerg": 0}
            for s in scens:
                by_race[s["our_race"]] += 1
                self.assertNotIn("origin_match_id", s)
                self.assertTrue(s["base75689_compat"]["compatible"])
                self.assertFalse(s["base75689_compat"]["quarantine_pro_imitation"])
            self.assertEqual(by_race, {"Protoss": 4, "Terran": 4, "Zerg": 4})
            self.assertEqual(pdb.lint_suite_construct_validity(scens, arena_mod=ARENA), [])
            cat_p = Path(tmp) / "defend-cliffs-v2.9.json"
            cat_p.write_text(json.dumps(suite), encoding="utf-8")
            self.assertEqual(pdb.validate_catalog_file(cat_p), [])

    def test_pro_harass_v30_suite_balanced_and_construct_valid(self):
        with tempfile.TemporaryDirectory() as tmp:
            maps_dir = Path(tmp) / "maps"
            maps_dir.mkdir()
            (maps_dir / "AcropolisAIE.SC2Map").write_bytes(b"")
            suite = pdb.build_pro_harass_v30_suite(maps_dir)
            scens = suite["scenarios"]
            self.assertEqual(len(scens), 12)
            self.assertEqual(len(suite["tactics_covered"]), 12)
            by_race = {"Protoss": 0, "Terran": 0, "Zerg": 0}
            by_id = {s["id"]: s for s in scens}
            for s in scens:
                by_race[s["our_race"]] += 1
                self.assertNotIn("origin_match_id", s)
                self.assertTrue(s["base75689_compat"]["compatible"])
                self.assertFalse(s["base75689_compat"]["quarantine_pro_imitation"])
            self.assertEqual(by_race, {"Protoss": 4, "Terran": 4, "Zerg": 4})
            # Verify #444/#445 construct-validity polish invariants.
            self.assertTrue(any(u[0] == "nexus" for u in by_id["harass30-01-zvp-burrowed-ling-tumor-exp-denial"]["p2_units"]))
            s08 = by_id["harass30-08-pvz-sentry-hallucination-soak-concave"]
            self.assertLess(s08["p1_energy"]["sentry"], 100.0)
            self.assertGreaterEqual(s08["p1_energy"]["sentry"], 75.0)
            s09 = by_id["harass30-09-tvp-ghost-nuke-zone-and-emp"]
            self.assertGreaterEqual(s09.get("p1_pre_armed_nuke", 0), 1)
            self.assertEqual(ARENA.UNIT_IDS["ghost-academy"], 26)
            self.assertIn(26, ARENA.STRUCTURE_IDS)
            self.assertIn(26, ARENA.PURE_UNARMED_IDS)
            self.assertEqual(pdb.lint_suite_construct_validity(scens, arena_mod=ARENA), [])
            cat_p = Path(tmp) / "pro-harass-v3.0.json"
            cat_p.write_text(json.dumps(suite), encoding="utf-8")
            self.assertEqual(pdb.validate_catalog_file(cat_p), [])
            # Verify non-Terran pre-armed nuke validation error.
            bad_nk = Path(tmp) / "bad_nuke.json"
            bad_sc = dict(s09, id="bad-nuke-race", our_race="Protoss", p1_upgrades=[])
            bad_nk.write_text(json.dumps({"schema_version": 3, "scenarios": [bad_sc]}), encoding="utf-8")
            self.assertTrue(any("p1_pre_armed_nuke" in e for e in pdb.validate_catalog_file(bad_nk)))

    def test_shortfalls_v31_suite_balanced_and_construct_valid(self):
        with tempfile.TemporaryDirectory() as tmp:
            maps_dir = Path(tmp) / "maps"
            maps_dir.mkdir()
            (maps_dir / "AcropolisAIE.SC2Map").write_bytes(b"")
            suite = pdb.build_shortfalls_v31_suite(maps_dir)
            scens = suite["scenarios"]
            self.assertEqual(len(scens), 12)
            self.assertEqual(len(suite["buckets_covered"]), 4)
            by_race = {"Protoss": 0, "Terran": 0, "Zerg": 0}
            by_bucket: dict[str, int] = {}
            all_units: set[str] = set()
            for s in scens:
                by_race[s["our_race"]] += 1
                b = s["shortfall_bucket"]
                by_bucket[b] = by_bucket.get(b, 0) + 1
                self.assertNotIn("origin_match_id", s)
                self.assertTrue(s["base75689_compat"]["compatible"])
                self.assertFalse(s["base75689_compat"]["quarantine_pro_imitation"])
                for u in s["p1_units"] + s["p2_units"]:
                    all_units.add(str(u[0]))
            self.assertEqual(by_race, {"Protoss": 4, "Terran": 4, "Zerg": 4})
            self.assertEqual(
                by_bucket,
                {
                    "t3_air_attrition": 3,
                    "siege_fortified_breach": 3,
                    "stealth_standoff_break": 3,
                    "active_recon_and_exp_blocker": 3,
                },
            )
            self.assertNotIn("raven", all_units)
            for req_u in (
                "orbital-command",
                "sensor-tower",
                "oracle-stasis-trap",
                "widow-mine-burrowed",
                "zergling-burrowed",
                "overseer",
                "overlord",
                "sentry",
                "observer",
            ):
                self.assertIn(req_u, all_units)
            self.assertEqual(pdb.lint_suite_construct_validity(scens, arena_mod=ARENA), [])
            cat_p = Path(tmp) / "shortfalls-v3.1.json"
            cat_p.write_text(json.dumps(suite), encoding="utf-8")
            self.assertEqual(pdb.validate_catalog_file(cat_p), [])

    def test_hazard_train_v33_suite_balanced_and_construct_valid(self):
        with tempfile.TemporaryDirectory() as tmp:
            maps_dir = Path(tmp) / "maps"
            maps_dir.mkdir()
            (maps_dir / "AcropolisAIE.SC2Map").write_bytes(b"")
            suite = pdb.build_hazard_train_v33_suite(maps_dir)
            scens = suite["scenarios"]
            self.assertEqual(len(scens), 18)
            for s in scens:
                self.assertEqual(s["source"], "synthetic-hazard-train-v3.3")
                self.assertNotIn("origin_match_id", s)
                self.assertTrue(s["base75689_compat"]["compatible"])
                self.assertFalse(s["base75689_compat"]["quarantine_pro_imitation"])
            self.assertEqual(pdb.lint_suite_construct_validity(scens, arena_mod=ARENA), [])
            cat_p = Path(tmp) / "hazard-train-v3.3.json"
            cat_p.write_text(json.dumps(suite), encoding="utf-8")
            self.assertEqual(pdb.validate_catalog_file(cat_p), [])

    def test_prod_gaps_v34_suite_balanced_and_construct_valid(self):
        with tempfile.TemporaryDirectory() as tmp:
            maps_dir = Path(tmp) / "maps"
            maps_dir.mkdir()
            (maps_dir / "AcropolisAIE.SC2Map").write_bytes(b"")
            suite = pdb.build_prod_gaps_v34_suite(maps_dir)
            scens = suite["scenarios"]
            self.assertEqual(len(scens), 9)
            by_race = {"Protoss": 0, "Terran": 0, "Zerg": 0}
            matchups: set[str] = set()
            all_units: set[str] = set()
            for s in scens:
                self.assertEqual(s["source"], "prod-gaps-v3.4")
                self.assertNotIn("origin_match_id", s)
                by_race[s["our_race"]] += 1
                matchups.add(f"{s['our_race'][0]}v{s['enemy_race'][0]}")
                for u in s["p1_units"] + s["p2_units"]:
                    all_units.add(str(u[0]))
            self.assertEqual(by_race, {"Protoss": 3, "Terran": 3, "Zerg": 3})
            self.assertEqual(
                matchups,
                {"TvT", "TvZ", "TvP", "PvP", "PvT", "PvZ", "ZvZ", "ZvP", "ZvT"},
            )
            for req_u in (
                "raven",
                "liberator",
                "siege-tank-sieged",
                "shield-battery",
                "pylon",
                "adept",
                "swarm-host",
                "spine-crawler",
                "creep-tumor-burrowed",
                "colossus",
                "marauder",
                "viking-fighter",
                "ghost",
                "high-templar",
                "archon",
                "observer",
                "lurker-mp",
                "lurker-mp-burrowed",
                "ravager",
                "baneling",
            ):
                self.assertIn(req_u, all_units)
            self.assertEqual(pdb.lint_suite_construct_validity(scens, arena_mod=ARENA), [])
            pg02 = next(s for s in scens if s["id"] == "pg34-02-pvp-stalker-immortal-battery-vs-glaive-adepts")
            pg02_p2 = pdb._count_unit_entries(pg02["p2_units"])
            self.assertEqual(pg02_p2.get("adept"), 15)
            pg02_v1 = pdb.roster_value(pdb._count_unit_entries(pg02["p1_units"]))
            pg02_v2 = pdb.roster_value(pg02_p2)
            self.assertGreaterEqual(pg02_v1 / pg02_v2, 1.0)
            self.assertLessEqual(pg02_v1 / pg02_v2, 1.25)
            cat_p = Path(tmp) / "prod-gaps-v3.4.json"
            cat_p.write_text(json.dumps(suite), encoding="utf-8")
            self.assertEqual(pdb.validate_catalog_file(cat_p), [])


if __name__ == "__main__":
    unittest.main()
