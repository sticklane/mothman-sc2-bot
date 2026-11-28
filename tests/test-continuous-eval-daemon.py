#!/usr/bin/env python3
"""Unit tests for tools/continuous-eval-daemon.py and run-local-sc2-arena.py hooks.

Pure Python stdlib unittest (< 2s, zero live SC2 containers).
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from typing import Any


REPO_ROOT = Path(__file__).resolve().parent.parent
DAEMON_PATH = REPO_ROOT / "tools" / "continuous-eval-daemon.py"
ARENA_PATH = REPO_ROOT / "tools" / "run-local-sc2-arena.py"


def _load_module(name: str, path: Path) -> Any:
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


CE = _load_module("continuous_eval_daemon_under_test", DAEMON_PATH)
ARENA = _load_module("run_local_sc2_arena_under_test", ARENA_PATH)


def _make_synthetic_arena(root: Path, num_core: int = 14, num_unseen: int = 12) -> tuple[Path, tuple[str, ...]]:
    arena_dir = root / "arena"
    bots_dir = arena_dir / "bots"
    maps_dir = arena_dir / "maps"
    bots_dir.mkdir(parents=True, exist_ok=True)
    maps_dir.mkdir(parents=True, exist_ok=True)

    roster_entries: list[dict[str, Any]] = []
    canary_list: list[str] = []
    races = ("Z", "T", "P")
    total = num_core + num_unseen
    for i in range(total):
        name = f"SynthBot_{i+1:02d}"
        bdir = bots_dir / name
        bdir.mkdir(parents=True, exist_ok=True)
        (bdir / "run.py").write_text("# stub\n", encoding="utf-8")
        is_core = i < num_core
        roster_entries.append({
            "name": name,
            "race": races[i % 3],
            "type": "python",
            "elo": 1200 + i * 10,
            "aiarena_id": 100 + i,
            "gauntlet_core": is_core,
            "active_comp38": True,
            "archetype": "macro",
            "tier": "mid",
        })
        if i < 6:
            canary_list.append(name)

    (bots_dir / "roster.json").write_text(
        json.dumps({"bots": roster_entries}, indent=2) + "\n", encoding="utf-8"
    )

    map_names = [f"SynthMap_{i+1:02d}" for i in range(6)]
    for mn in map_names:
        (maps_dir / f"{mn}.SC2Map").write_bytes(b"SC2MAP")
    (maps_dir / "maps_manifest.json").write_text(
        json.dumps(
            {"maps": [{"name": mn, "filename": f"{mn}.SC2Map"} for mn in map_names]},
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )
    return arena_dir, tuple(canary_list)


def _make_fake_repo(root: Path) -> Path:
    repo = root / "fake_repo"
    (repo / ".git").mkdir(parents=True)
    (repo / ".git" / "HEAD").write_text("ref: refs/heads/main\n", encoding="utf-8")
    (repo / ".jj").mkdir(parents=True)
    (repo / ".jj" / "store").write_text("jj", encoding="utf-8")
    (repo / "scratch").mkdir(parents=True)
    (repo / "scratch" / "temp.txt").write_text("scratch", encoding="utf-8")
    (repo / "lib" / "compiled").mkdir(parents=True)
    (repo / "lib" / "bot.rkt").write_text("#lang racket/base\n", encoding="utf-8")
    (repo / "lib" / "compiled" / "bot_rkt.zo").write_bytes(b"zo")
    (repo / "tools" / "__pycache__").mkdir(parents=True)
    (repo / "tools" / "__pycache__" / "x.pyc").write_bytes(b"pyc")
    (repo / "ladder" / ".cache" / "racket_runtime" / "bin").mkdir(parents=True)
    (repo / "ladder" / ".cache" / "mothman_standalone_elf").write_bytes(b"ELF")
    (repo / "ladder" / ".cache" / "racket_runtime" / "bin" / "racket").write_bytes(b"RKT")
    (repo / "ladder" / "Mothman-Z.zip").write_bytes(b"PK\x05\x06" + b"\x00" * 18)
    return repo


class TestContinuousEvalDaemon(unittest.TestCase):
    def test_arena_hooks_snapshot_meta_and_match_file_modes(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            snap = root / "snap_dir"
            snap.mkdir()
            (snap / ".snapshot_meta.json").write_text(
                json.dumps({"rev_id": "iter88f_abcd1234_99887766", "commit_id": "99887766"}) + "\n",
                encoding="utf-8",
            )
            # No .git or .jj exists in snap_dir; get_repo_commit must read .snapshot_meta.json
            self.assertEqual(ARENA.get_repo_commit(snap), "iter88f_abcd1234_99887766")

            arena_dir, canary = _make_synthetic_arena(root, num_core=6, num_unseen=2)
            roster = ARENA.load_roster(arena_dir / "bots")
            maps = ARENA.discover_maps(arena_dir / "maps", "season")
            mf = root / "matches.json"
            mf.write_text(
                json.dumps({
                    "matches": [
                        {
                            "bot": "Mothman-Z",
                            "opponent": "Mothman-Z",
                            "p1_mode": "source",
                            "p2_mode": "zip",
                            "p2_alias": "Mothman-Z-Base",
                            "cohort": "selfplay",
                            "random_seed": 4242,
                        },
                        {
                            "bot": "Mothman-P",
                            "opponent": canary[0],
                            "p1_mode": "source",
                            "cohort": "core",
                        },
                    ]
                }),
                encoding="utf-8",
            )
            fake_args = SimpleNamespace(
                bench_seed="mothman-v1",
                cheese_profile=None,
                p2_cheese_profile=None,
                cheese_defense_drill=False,
                match_file=str(mf),
                mothman_mode="source",
            )
            tasks = ARENA.build_match_tasks(
                fake_args, roster, maps, arena_dir, REPO_ROOT, stage_mothman=False
            )
            self.assertEqual(len(tasks), 2)
            t0, t1 = tasks[0], tasks[1]
            self.assertEqual(t0.bot1.name, "Mothman-Z")
            self.assertEqual(t0.bot1.bot_mode, "source")
            self.assertEqual(t0.bot2.name, "Mothman-Z-Base")
            self.assertEqual(t0.bot2.source_bot_name, "Mothman-Z")
            self.assertEqual(t0.bot2.bot_mode, "zip")
            self.assertEqual(t0.cohort, "selfplay")
            self.assertEqual(t0.random_seed, 4242)
            self.assertEqual(t1.bot1.name, "Mothman-P")
            self.assertEqual(t1.bot2.name, canary[0])
            self.assertEqual(t1.cohort, "core")

    def test_cow_snapshot_exclusions_meta_and_gc(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake_repo = _make_fake_repo(root)
            snaps_dir = root / "snapshots"
            state_dir = root / "continuous_eval"
            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            try:
                m1 = CE.create_repo_snapshot(fake_repo, snaps_dir, label="s1", explicit_rev_id="rev_01")
                s1_dir = Path(m1["snapshot_dir"])
                self.assertTrue((s1_dir / "lib" / "bot.rkt").is_file())
                self.assertTrue((s1_dir / "ladder" / "Mothman-Z.zip").is_file())
                self.assertTrue((s1_dir / "ladder" / ".cache" / "racket_runtime" / "bin" / "racket").is_file())
                self.assertFalse((s1_dir / ".git").exists())
                self.assertFalse((s1_dir / ".jj").exists())
                self.assertFalse((s1_dir / "scratch").exists())
                self.assertFalse((s1_dir / "lib" / "compiled" / "bot_rkt.zo").exists())
                self.assertFalse((s1_dir / "tools" / "__pycache__").exists())
                self.assertFalse((s1_dir / "ladder" / ".cache" / "mothman_standalone_elf").exists())

                meta_doc = json.loads((s1_dir / ".snapshot_meta.json").read_text(encoding="utf-8"))
                for key in ("rev_id", "jj_change_id", "commit_id", "label", "created_at", "parent_commit"):
                    self.assertIn(key, meta_doc)
                self.assertEqual(meta_doc["rev_id"], "rev_01")

                # Create 3 more snapshots with monotonically increasing timestamps; mark rev_01 active so GC keeps it
                m2 = CE.create_repo_snapshot(fake_repo, snaps_dir, label="s2", explicit_rev_id="rev_02")
                m3 = CE.create_repo_snapshot(fake_repo, snaps_dir, label="s3", explicit_rev_id="rev_03")
                m4 = CE.create_repo_snapshot(fake_repo, snaps_dir, label="s4", explicit_rev_id="rev_04")
                for idx, m in enumerate((m1, m2, m3, m4), start=1):
                    p = Path(m["snapshot_dir"]) / ".snapshot_meta.json"
                    d = json.loads(p.read_text(encoding="utf-8"))
                    d["created_at"] = f"2026-11-28T00:00:0{idx}Z"
                    p.write_text(json.dumps(d) + "\n", encoding="utf-8")

                with conn:
                    conn.execute(
                        "INSERT INTO revisions (rev_id, label, snapshot_dir, status, created_at) "
                        "VALUES (?, ?, ?, 'active', ?)",
                        ("rev_01", "s1", m1["snapshot_dir"], "2026-11-28T00:00:01Z"),
                    )
                    conn.execute(
                        "INSERT INTO revisions (rev_id, label, snapshot_dir, status, created_at) "
                        "VALUES (?, ?, ?, 'superseded', ?)",
                        ("rev_02", "s2", m2["snapshot_dir"], "2026-11-28T00:00:02Z"),
                    )

                removed = CE.gc_snapshots(conn, snaps_dir, keep=2)
                # rev_04 and rev_03 are top 2 newest; rev_01 is active/protected; only rev_02 is deleted!
                self.assertEqual(len(removed), 1)
                self.assertTrue(Path(m1["snapshot_dir"]).is_dir())
                self.assertFalse(Path(m2["snapshot_dir"]).is_dir())
                self.assertTrue(Path(m3["snapshot_dir"]).is_dir())
                self.assertTrue(Path(m4["snapshot_dir"]).is_dir())
            finally:
                conn.close()

    def test_seed_baseline_from_score_and_tactics_json(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            state_dir = root / "continuous_eval"
            score_path = root / "iter88_score.json"
            summary_path = root / "summary.json"
            tactics_path = root / "tactics.json"

            score_path.write_text(
                json.dumps({
                    "schema_version": 2,
                    "matches": [
                        {
                            "our_bot": "Mothman-Z",
                            "our_race": "Zerg",
                            "opp_bot": "SynthBot_01",
                            "opp_cohort": "core_12",
                            "map_canon": "SynthMap_01",
                            "result": "win",
                            "state_outcome": "win",
                            "game_state_score": 0.942,
                            "trade_ratio": 1.85,
                            "duration_sec": 620.0,
                            "avg_step_ms": 14.2,
                            "p95_step_ms": 24.5,
                            "crashes": 0,
                            "action_rejects": 0,
                            "own_base_retreat_ticks": 1,
                            "gas_rich_min_starved": False,
                            "supply_block_pct": 1.4,
                            "our_w6": 46,
                            "anomalies": {"self_cancel_loop": 0},
                        },
                        {
                            "our_bot": "Mothman-T",
                            "our_race": "Terran",
                            "opp_bot": "Mothman-T-Base",
                            "opp_cohort": "selfplay",
                            "is_selfplay": True,
                            "map_canon": "SynthMap_02",
                            "result": "win",
                            "state_outcome": "win",
                            "game_state_score": 0.985,
                            "trade_ratio": 2.1,
                            "duration_sec": 540.0,
                            "avg_step_ms": 13.0,
                            "p95_step_ms": 22.0,
                            "crashes": 0,
                            "action_rejects": 0,
                            "own_base_retreat_ticks": 0,
                            "gas_rich_min_starved": True,
                            "supply_block_pct": 2.1,
                            "our_w6": 41,
                            "anomalies": {"self_cancel_loop": 0},
                        },
                    ],
                }),
                encoding="utf-8",
            )
            summary_path.write_text(
                json.dumps({
                    "matches": [
                        {
                            "bot1": "Mothman-Z",
                            "bot2": "SynthBot_01",
                            "random_seed": 777,
                            "replay_path": "/tmp/r1.SC2Replay",
                            "our_log_path": "/tmp/l1.log",
                            "apm_cap_drops": {"by_tier": {"P0": 3, "P1": 9}},
                        }
                    ]
                }),
                encoding="utf-8",
            )
            tactics_path.write_text(
                json.dumps({
                    "opponent_mode": "dummy",
                    "scenarios": [
                        {
                            "id": "sc2-real-z01",
                            "category": "kiting-concave",
                            "terrain": "open",
                            "race": "Zerg",
                            "enemy_race": "Terran",
                            "winner": "Mothman",
                            "trade_ratio": 2.45,
                            "p1_lost_val": 200.0,
                            "p2_lost_val": 900.0,
                            "loops_simulated": 240,
                        }
                    ],
                }),
                encoding="utf-8",
            )

            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            try:
                res = CE.seed_baseline(
                    conn,
                    rev_id="r28_base",
                    label="R28 Baseline",
                    from_score_json=score_path,
                    from_tactics_json=tactics_path,
                    state_dir=state_dir,
                )
                self.assertEqual(res["ladder_inserted"], 2)
                self.assertEqual(res["tactics_inserted"], 1)

                r0 = dict(
                    conn.execute(
                        "SELECT * FROM ladder_results WHERE rev_id = 'r28_base' AND bot = 'Mothman-Z'"
                    ).fetchone()
                )
                self.assertAlmostEqual(r0["game_score"], 94.2, places=2)
                self.assertEqual(r0["opp_cohort"], "core")
                self.assertEqual(r0["apm_p0_drops"], 3)
                self.assertEqual(r0["apm_p1_drops"], 9)
                self.assertEqual(r0["random_seed"], 777)
                self.assertEqual(r0["w6_workers"], 46)

                r1 = dict(
                    conn.execute(
                        "SELECT * FROM ladder_results WHERE rev_id = 'r28_base' AND bot = 'Mothman-T'"
                    ).fetchone()
                )
                self.assertEqual(r1["opp_cohort"], "selfplay")
                self.assertEqual(r1["grm_flag"], 1)

                t0 = dict(
                    conn.execute(
                        "SELECT * FROM tactics_results WHERE rev_id = 'r28_base'"
                    ).fetchone()
                )
                self.assertEqual(t0["passed"], 1)
                self.assertAlmostEqual(t0["trade_ratio"], 2.45, places=2)
                self.assertAlmostEqual(t0["win_margin"], 700.0, places=1)
            finally:
                conn.close()

    def test_tiered_queue_generation_equals_exact_all84(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            arena_dir, canary = _make_synthetic_arena(root, num_core=14, num_unseen=12)
            fake_repo = _make_fake_repo(root)
            state_dir = root / "continuous_eval"
            snaps_dir = root / "snapshots"
            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            try:
                res = CE.enqueue_revision(
                    conn=conn,
                    repo_dir=fake_repo,
                    arena_dir=arena_dir,
                    state_dir=state_dir,
                    snapshots_dir=snaps_dir,
                    label="test84",
                    tiers_spec="all",
                    canary_opponents=canary,
                )
                rev_id = res["rev_id"]
                t1 = conn.execute(
                    "SELECT * FROM ladder_queue WHERE rev_id = ? AND tier = 'tier1_sentinel'",
                    (rev_id,),
                ).fetchall()
                t2 = conn.execute(
                    "SELECT * FROM ladder_queue WHERE rev_id = ? AND tier = 'tier2_full84'",
                    (rev_id,),
                ).fetchall()
                t3 = conn.execute(
                    "SELECT * FROM ladder_queue WHERE rev_id = ? AND tier = 'tier3_multiseed'",
                    (rev_id,),
                ).fetchall()

                self.assertEqual(len(t1), 24)  # 18 canary + 6 SELF_6
                self.assertEqual(len(t2), 60)  # remaining 20 opponents x 3 races
                self.assertEqual(len(t1) + len(t2), 84)
                self.assertEqual(len(t3), 156)  # 78 rotated + 78 cheese radar

                self6 = [dict(r) for r in t1 if r["cohort"] == "selfplay"]
                self.assertEqual(len(self6), 6)
                for sp in self6:
                    self.assertEqual(sp["p2_mode"], "zip")
                    self.assertTrue(sp["p2_alias"].endswith("-Base"))

                # tier1 + tier2 must be 84 pairwise-distinct (bot, effective_opponent) matchups
                keys_84 = {(r["bot"], r["p2_alias"] or r["opponent"]) for r in list(t1) + list(t2)}
                self.assertEqual(len(keys_84), 84)

                # Tactics shards: 6 + 12 + 6 = 24
                t_counts = {
                    row["tier"]: row["cnt"]
                    for row in conn.execute(
                        "SELECT tier, COUNT(*) AS cnt FROM tactics_queue WHERE rev_id = ? GROUP BY tier",
                        (rev_id,),
                    ).fetchall()
                }
                self.assertEqual(
                    t_counts,
                    {"tier1_core_dummy": 6, "tier2_all_dummy": 12, "tier3_core_self": 6},
                )
            finally:
                conn.close()

    def test_preemption_preserves_inflight_attribution(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            arena_dir, canary = _make_synthetic_arena(root, num_core=6, num_unseen=2)
            fake_repo = _make_fake_repo(root)
            state_dir = root / "continuous_eval"
            snaps_dir = root / "snapshots"
            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            enq1 = CE.enqueue_revision(
                conn=conn,
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                label="revA",
                tiers_spec="tier1_sentinel",
                canary_opponents=canary,
            )
            rev_a = enq1["rev_id"]

            started_ev = threading.Event()
            release_ev = threading.Event()
            completed_revs: list[str] = []

            def mock_ladder_runner(item: dict[str, Any], _rev_meta: dict[str, Any], _wa: Path) -> dict[str, Any]:
                if item["rev_id"] == rev_a and not started_ev.is_set():
                    started_ev.set()
                    release_ev.wait(timeout=5.0)
                completed_revs.append(item["rev_id"])
                return {
                    "rev_id": item["rev_id"],
                    "queue_id": item["id"],
                    "tier": item["tier"],
                    "bot": item["bot"],
                    "our_race": CE.normalize_race_full("", item["bot"]),
                    "opponent": item["p2_alias"] or item["opponent"],
                    "opp_cohort": item["cohort"],
                    "map_name": item["map_name"],
                    "random_seed": item["random_seed"],
                    "result": "win",
                    "state_result": "win",
                    "game_score": 88.0,
                    "trade_ratio": 1.7,
                    "duration_sec": 420.0,
                    "step_avg_ms": 12.0,
                    "step_p95_ms": 21.0,
                    "crashes": 0,
                    "wire_rejects": 0,
                    "self_cancel": 0,
                    "arbiter_error": 0,
                    "own_retreat_ticks": 0,
                    "grm_flag": 0,
                    "apm_p0_drops": 0,
                    "apm_p1_drops": 0,
                    "supply_block_pct": 1.0,
                    "w6_workers": 44,
                    "finished_at": CE.utc_now_iso(),
                }

            daemon = CE.EvalDaemon(
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                ladder_workers=1,
                tactics_workers=0,
                max_total_sc2=4,
                poll_sec=0.05,
                once=True,
                ladder_runner=mock_ladder_runner,
                active_sc2_counter=lambda: 0,
            )
            t = threading.Thread(target=daemon.run_forever, kwargs={"write_pid": False}, daemon=True)
            t.start()
            self.assertTrue(started_ev.wait(timeout=3.0))

            # Preempt revA while 1 item is in-flight
            enq2 = CE.enqueue_revision(
                conn=conn,
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                label="revB",
                tiers_spec="tier1_sentinel",
                preempt=True,
                canary_opponents=canary,
            )
            rev_b = enq2["rev_id"]
            self.assertEqual(enq2["superseded_ladder"], 23)

            rev_a_status = conn.execute(
                "SELECT status FROM revisions WHERE rev_id = ?", (rev_a,)
            ).fetchone()["status"]
            self.assertEqual(rev_a_status, "draining")

            # Let in-flight item finish and drain revB
            release_ev.set()
            t.join(timeout=10.0)
            self.assertFalse(t.is_alive())

            cnt_a = conn.execute(
                "SELECT COUNT(*) AS c FROM ladder_results WHERE rev_id = ?", (rev_a,)
            ).fetchone()["c"]
            cnt_b = conn.execute(
                "SELECT COUNT(*) AS c FROM ladder_results WHERE rev_id = ?", (rev_b,)
            ).fetchone()["c"]
            final_a_status = conn.execute(
                "SELECT status FROM revisions WHERE rev_id = ?", (rev_a,)
            ).fetchone()["status"]
            self.assertEqual(cnt_a, 1)  # In-flight item attributed to revA!
            self.assertEqual(cnt_b, 24)  # Full revB tier1_sentinel completed!
            self.assertEqual(final_a_status, "superseded")
            conn.close()

    def test_streaming_regression_detector_ownret_grm_gs_apm_and_tactics(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            state_dir = root / "continuous_eval"
            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            try:
                now = CE.utc_now_iso()
                with conn:
                    conn.execute(
                        "INSERT INTO revisions (rev_id, label, status, created_at) "
                        "VALUES ('base_r27', 'R27', 'baseline', ?)",
                        (now,),
                    )
                    conn.execute(
                        "INSERT INTO revisions (rev_id, label, baseline_rev_id, status, created_at) "
                        "VALUES ('cand_88d', '88D-like', 'base_r27', 'active', ?)",
                        (now,),
                    )
                    # Seed 5 Zerg + 3 Terran baseline ladder matches (clean)
                    base_matches = [
                        ("Mothman-Z", "Zerg", f"Opp_{i}", "core", "win", 82.0, 0 if i < 4 else 1, 0, 2)
                        for i in range(1, 6)
                    ] + [
                        ("Mothman-T", "Terran", f"Opp_{i}", "core", "win", 78.0, 0, 0, 2)
                        for i in range(1, 4)
                    ]
                    for bot, race, opp, coh, res, gs, own_ret, grm, p0 in base_matches:
                        conn.execute(
                            """
                            INSERT INTO ladder_results
                                (rev_id, tier, bot, our_race, opponent, opp_cohort,
                                 result, state_result, game_score, trade_ratio, duration_sec,
                                 step_avg_ms, step_p95_ms, own_retreat_ticks, grm_flag,
                                 apm_p0_drops, finished_at)
                            VALUES ('base_r27', 'baseline', ?, ?, ?, ?, ?, ?, ?, 1.6, 600, 14, 24, ?, ?, ?, ?)
                            """,
                            (bot, race, opp, coh, res, res, gs, own_ret, grm, p0, now),
                        )

                    # Seed 4 baseline tactical drills in category 'kiting-concave' (all PASS, trade=2.0)
                    for i in range(1, 5):
                        CE.upsert_tactics_result(
                            conn,
                            {
                                "rev_id": "base_r27",
                                "opponent_mode": "dummy",
                                "scenario_id": f"scen-{i:02d}",
                                "category": "kiting-concave",
                                "terrain": "open",
                                "race": "Zerg",
                                "enemy_race": "Terran",
                                "passed": 1,
                                "trade_ratio": 2.0,
                                "win_margin": 500.0,
                                "our_surviving_val": 800.0,
                                "enemy_surviving_val": 0.0,
                                "elapsed_frames": 220,
                                "step_p95_ms": 18.0,
                                "finished_at": now,
                            },
                        )

                # Stream 5 regressed Zerg matches (88D-like: ownRet spikes 1 -> 15 ticks, GRM 0% -> 60%, GS -30, APM P0 2 -> 28, wire_reject=1 on match 1)
                for idx in range(1, 6):
                    row = {
                        "rev_id": "cand_88d",
                        "tier": "tier1_sentinel",
                        "bot": "Mothman-Z",
                        "our_race": "Zerg",
                        "opponent": f"Opp_{idx}",
                        "opp_cohort": "core",
                        "map_name": "SynthMap_01",
                        "result": "loss",
                        "state_result": "loss",
                        "game_score": 52.0,
                        "trade_ratio": 0.7,
                        "duration_sec": 700.0,
                        "step_avg_ms": 19.0,
                        "step_p95_ms": 47.0 if idx == 1 else 26.0,
                        "crashes": 0,
                        "wire_rejects": 1 if idx == 1 else 0,
                        "self_cancel": 0,
                        "arbiter_error": 0,
                        "own_retreat_ticks": 3,
                        "grm_flag": 1 if idx <= 3 else 0,
                        "apm_p0_drops": 28,
                        "finished_at": now,
                    }
                    with conn:
                        conn.execute(
                            """
                            INSERT INTO ladder_results
                                (rev_id, tier, bot, our_race, opponent, opp_cohort, map_name,
                                 result, state_result, game_score, trade_ratio, duration_sec,
                                 step_avg_ms, step_p95_ms, crashes, wire_rejects, self_cancel,
                                 arbiter_error, own_retreat_ticks, grm_flag, apm_p0_drops, finished_at)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                            (
                                row["rev_id"], row["tier"], row["bot"], row["our_race"],
                                row["opponent"], row["opp_cohort"], row["map_name"],
                                row["result"], row["state_result"], row["game_score"],
                                row["trade_ratio"], row["duration_sec"], row["step_avg_ms"],
                                row["step_p95_ms"], row["crashes"], row["wire_rejects"],
                                row["self_cancel"], row["arbiter_error"],
                                row["own_retreat_ticks"], row["grm_flag"],
                                row["apm_p0_drops"], row["finished_at"],
                            ),
                        )
                        CE.evaluate_ladder_alerts(conn, "cand_88d", latest_row=row)

                # Stream 3 regressed tactical scenarios (2 PASS->FAIL flips + trade drops)
                for i in range(1, 4):
                    trow = {
                        "rev_id": "cand_88d",
                        "opponent_mode": "dummy",
                        "scenario_id": f"scen-{i:02d}",
                        "category": "kiting-concave",
                        "terrain": "open",
                        "race": "Zerg",
                        "enemy_race": "Terran",
                        "passed": 0 if i <= 2 else 1,
                        "trade_ratio": 0.9 if i <= 2 else 1.8,
                        "win_margin": -200.0 if i <= 2 else 400.0,
                        "our_surviving_val": 100.0,
                        "enemy_surviving_val": 300.0,
                        "elapsed_frames": 300,
                        "step_p95_ms": 20.0,
                        "finished_at": now,
                    }
                    with conn:
                        CE.upsert_tactics_result(conn, trow)
                        CE.evaluate_tactics_alerts(conn, "cand_88d", latest_row=trow)

                alerts = [
                    dict(r)
                    for r in conn.execute("SELECT * FROM alerts WHERE rev_id = 'cand_88d'").fetchall()
                ]
                kinds_metrics = {(a["kind"], a["scope"], a["metric"]) for a in alerts}
                self.assertIn(("hard_fault", "Mothman-Z_vs_Opp_1", "wire_rejects"), kinds_metrics)
                self.assertIn(("perf_fault", "Mothman-Z_vs_Opp_1", "step_p95_ms"), kinds_metrics)
                self.assertIn(("physics_regression", "race:Zerg", "own_retreat_ticks"), kinds_metrics)
                self.assertIn(("econ_regression", "race:Zerg", "grm_rate"), kinds_metrics)
                self.assertIn(("apm_regression", "race:Zerg", "apm_p0_drops"), kinds_metrics)
                self.assertIn(("gs_regression", "race:Zerg", "game_score"), kinds_metrics)
                self.assertIn(("tactics_flip", "dummy:scen-01", "passed"), kinds_metrics)
                self.assertIn(("tactics_trade_drop", "dummy:scen-01", "trade_ratio"), kinds_metrics)
                self.assertIn(("tactics_category_drop", "dummy:cat:kiting-concave", "category_pass_rate"), kinds_metrics)
            finally:
                conn.close()

    def test_max_total_sc2_throttling_pause_and_live_streaming(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            arena_dir, canary = _make_synthetic_arena(root, num_core=6, num_unseen=0)
            fake_repo = _make_fake_repo(root)
            state_dir = root / "continuous_eval"
            snaps_dir = root / "snapshots"
            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            enq = CE.enqueue_revision(
                conn=conn,
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                label="throttle_test",
                tiers_spec="tier1_core_dummy",
                canary_opponents=canary,
            )
            rev_id = enq["rev_id"]
            # Trim to 1 tactics shard for snappy test
            with conn:
                conn.execute("DELETE FROM tactics_queue WHERE shard_index > 0")

            # Start both paused AND saturated (active SC2 = 10 >= max_total_sc2 = 10)
            (state_dir / "daemon.pause").write_text("paused\n", encoding="utf-8")
            ext_count = [10]
            ran_shards: list[int] = []

            def mock_tactics_runner(
                item: dict[str, Any],
                _rev_meta: dict[str, Any],
                _sjsonl: Path,
                _ojson: Path,
                on_record: Any,
            ) -> list[dict[str, Any]]:
                ran_shards.append(item["shard_index"])
                on_record({
                    "scenario_id": "sc2-stream-01",
                    "category": "spell-micro",
                    "terrain": "open",
                    "race": "Protoss",
                    "enemy_race": "Zerg",
                    "passed": True,
                    "trade_ratio": 3.1,
                    "win_margin": 600.0,
                    "our_surviving_val": 900.0,
                    "enemy_surviving_val": 0.0,
                    "elapsed_frames": 180,
                    "step_p95_ms": 14.5,
                })
                return []

            daemon = CE.EvalDaemon(
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                ladder_workers=0,
                tactics_workers=1,
                max_total_sc2=10,
                poll_sec=0.05,
                once=True,
                tactics_runner=mock_tactics_runner,
                active_sc2_counter=lambda: ext_count[0],
            )
            t = threading.Thread(target=daemon.run_forever, kwargs={"write_pid": False}, daemon=True)
            t.start()

            # While paused + saturated, nothing may launch
            time.sleep(0.18)
            self.assertEqual(ran_shards, [])

            # Unpause, still saturated at 10 -> still must NOT launch!
            (state_dir / "daemon.pause").unlink()
            time.sleep(0.18)
            self.assertEqual(ran_shards, [])

            # Drop active SC2 below cap -> shard immediately runs and streams record!
            ext_count[0] = 4
            t.join(timeout=5.0)
            self.assertFalse(t.is_alive())
            self.assertEqual(ran_shards, [0])

            # Verify live JSON files updated atomically
            status_doc = json.loads((state_dir / "latest_status.json").read_text(encoding="utf-8"))
            alerts_doc = json.loads((state_dir / "latest_alerts.json").read_text(encoding="utf-8"))
            self.assertEqual(status_doc["active_rev"], rev_id)
            self.assertEqual(status_doc["tactics_summary"]["n"], 1)
            self.assertEqual(status_doc["tactics_summary"]["passed"], 1)
            self.assertEqual(alerts_doc["count"], 0)
            conn.close()

    def test_cli_status_report_alerts_pause_resume(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            arena_dir, _ = _make_synthetic_arena(root, num_core=6, num_unseen=2)
            fake_repo = _make_fake_repo(root)
            state_dir = root / "continuous_eval"
            snaps_dir = root / "snapshots"
            base_args = [
                "--arena-dir", str(arena_dir),
                "--state-dir", str(state_dir),
                "--snapshots-dir", str(snaps_dir),
                "--repo-dir", str(fake_repo),
            ]

            def _run_cli(extra: list[str]) -> str:
                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    rc = CE.main(base_args + extra)
                self.assertEqual(rc, 0)
                return buf.getvalue()

            # Snapshot + enqueue + pause + resume
            snap_out = json.loads(_run_cli(["snapshot", "--label", "cli_test", "--json"]))
            self.assertTrue(Path(snap_out["snapshot_dir"]).is_dir())

            enq_out = json.loads(
                _run_cli([
                    "enqueue", "--label", "cli_run",
                    "--snapshot-dir", snap_out["snapshot_dir"],
                    "--tiers", "tier1", "--json",
                ])
            )
            rev_id = enq_out["rev_id"]

            _run_cli(["pause"])
            st_paused = json.loads(_run_cli(["status", "--json"]))
            self.assertTrue(st_paused["daemon"]["paused"])

            _run_cli(["resume"])
            st_resumed = json.loads(_run_cli(["status", "--json"]))
            self.assertFalse(st_resumed["daemon"]["paused"])
            self.assertEqual(st_resumed["active_rev"], rev_id)

            # Human-readable status & report
            st_txt = _run_cli(["status"])
            self.assertIn("Continuous Eval Daemon:", st_txt)
            rep_doc = json.loads(_run_cli(["report", "--rev", rev_id, "--json"]))
            for bucket in ("ALL", "EXT_Z", "EXT_T", "EXT_P", "SELF_6", "CORE", "UNSEEN"):
                self.assertIn(bucket, rep_doc["ladder_breakdown"])
            rep_txt = _run_cli(["report", "--rev", rev_id])
            self.assertIn("CONTINUOUS EVAL REPORT", rep_txt)

            # Insert a test alert and verify alerts + --ack
            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            with conn:
                CE._upsert_alert(
                    conn, rev_id, "", "hard_fault", "critical", "Mothman-Z_vs_X",
                    "crashes", 1.0, 0.0, 1, "Crash test"
                )
            conn.close()

            al_before = json.loads(_run_cli(["alerts", "--rev", rev_id, "--unacked-only", "--json"]))
            self.assertEqual(al_before["count"], 1)
            _run_cli(["alerts", "--rev", rev_id, "--ack", "--severity", "critical", "--json"])
            al_after = json.loads(_run_cli(["alerts", "--rev", rev_id, "--unacked-only", "--json"]))
            self.assertEqual(al_after["count"], 0)

    def test_self_cancel_loops_list_and_log_nonzero_guard(self) -> None:
        # 1. Per-match anomalies.self_cancel_loops list extraction in _extract_self_cancel_count and seed_baseline
        self.assertEqual(
            CE._extract_self_cancel_count({"anomalies": {"self_cancel_loops": []}}), 0
        )
        self.assertEqual(
            CE._extract_self_cancel_count({
                "anomalies": {
                    "self_cancel_loops": [
                        {"unit": "hatchery", "count": 3},
                        {"unit": "lair", "count": 2},
                    ]
                }
            }),
            2,
        )
        self.assertEqual(
            CE._extract_self_cancel_count({"anomalies": {"self_cancel_loop": 1}}), 1
        )

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            score_path = root / "score_loops.json"
            score_path.write_text(
                json.dumps({
                    "matches": [
                        {
                            "our_bot": "Mothman-Z",
                            "our_race": "Zerg",
                            "opp_bot": "SynthBot_01",
                            "opp_cohort": "core_12",
                            "result": "loss",
                            "game_state_score": 0.25,
                            "anomalies": {
                                "self_cancel_loops": [
                                    {"unit": "spawning_pool"},
                                    {"unit": "roach_warren"},
                                ]
                            },
                        },
                        {
                            "our_bot": "Mothman-P",
                            "our_race": "Protoss",
                            "opp_bot": "SynthBot_02",
                            "opp_cohort": "core_12",
                            "result": "win",
                            "game_state_score": 0.91,
                            "anomalies": {"self_cancel_loops": []},
                        },
                    ]
                }),
                encoding="utf-8",
            )
            conn = CE.open_db(root / "eval.sqlite")
            try:
                CE.seed_baseline(conn, rev_id="loops_rev", from_score_json=score_path)
                z_sc = conn.execute(
                    "SELECT self_cancel FROM ladder_results WHERE rev_id='loops_rev' AND bot='Mothman-Z'"
                ).fetchone()["self_cancel"]
                p_sc = conn.execute(
                    "SELECT self_cancel FROM ladder_results WHERE rev_id='loops_rev' AND bot='Mothman-P'"
                ).fetchone()["self_cancel"]
                self.assertEqual(z_sc, 2)
                self.assertEqual(p_sc, 0)
            finally:
                conn.close()

            # 2. Log parser must ignore `self_cancel=0` / `arbiter_error=0` and count real events / non-zero values
            clean_log = root / "clean.log"
            clean_log.write_text(
                "[SUMMARY] self_cancel=0 self-cancel=0 arbiter_error=0 arbiter-error: 0\n"
                "[INFO] status ok self_cancel_loops=0\n",
                encoding="utf-8",
            )
            t_clean = CE.parse_match_log_telemetry(clean_log)
            self.assertEqual(t_clean["self_cancel"], 0)
            self.assertEqual(t_clean["arbiter_error"], 0)

            fault_log = root / "fault.log"
            fault_log.write_text(
                "[WARN] self_cancel=2\n"
                "[SELF_CANCEL] canceled nexus loop\n"
                "[ARBITER_ERROR] invalid transition\n"
                "[SUMMARY] arbiter_error=3\n",
                encoding="utf-8",
            )
            t_fault = CE.parse_match_log_telemetry(fault_log)
            self.assertEqual(t_fault["self_cancel"], 3)
            self.assertEqual(t_fault["arbiter_error"], 4)

    def test_max_loadavg_throttling_and_dashboard_reader(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            arena_dir, canary = _make_synthetic_arena(root, num_core=6, num_unseen=0)
            fake_repo = _make_fake_repo(root)
            state_dir = root / "continuous_eval"
            snaps_dir = root / "snapshots"
            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            CE.enqueue_revision(
                conn=conn,
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                label="load_test",
                tiers_spec="tier1_core_dummy",
                canary_opponents=canary,
            )
            with conn:
                conn.execute("DELETE FROM tactics_queue WHERE shard_index > 0")
            conn.close()

            load_val = [24.5]
            ran: list[int] = []

            def mock_tactics_runner(
                item: dict[str, Any],
                _rev_meta: dict[str, Any],
                _sjsonl: Path,
                _ojson: Path,
                on_record: Any,
            ) -> list[dict[str, Any]]:
                ran.append(item["shard_index"])
                on_record({
                    "scenario_id": "sc2-load-01",
                    "category": "kiting-concave",
                    "terrain": "open",
                    "race": "Terran",
                    "enemy_race": "Zerg",
                    "passed": True,
                    "trade_ratio": 2.2,
                })
                return []

            daemon = CE.EvalDaemon(
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                ladder_workers=0,
                tactics_workers=1,
                max_total_sc2=10,
                max_loadavg=20.0,
                poll_sec=0.05,
                once=True,
                tactics_runner=mock_tactics_runner,
                active_sc2_counter=lambda: 0,
                loadavg_getter=lambda: load_val[0],
            )
            t = threading.Thread(target=daemon.run_forever, kwargs={"write_pid": False}, daemon=True)
            t.start()

            # Loadavg 24.5 >= 20.0 -> must defer launching
            time.sleep(0.18)
            self.assertEqual(ran, [])

            # Drop loadavg below 20.0 -> launches immediately
            load_val[0] = 12.0
            t.join(timeout=5.0)
            self.assertFalse(t.is_alive())
            self.assertEqual(ran, [0])

            # Verify update-dashboard-state.py fail-safe reader (no-op on empty dir, compact block when present)
            dash_mod = _load_module("update_dashboard_state_under_test", REPO_ROOT / "tools" / "update-dashboard-state.py")
            self.assertIsNone(dash_mod.collect_continuous_eval(root / "nonexistent_ce"))
            ce_block = dash_mod.collect_continuous_eval(state_dir)
            self.assertIsInstance(ce_block, dict)
            self.assertEqual(ce_block["tactics_summary"]["passed"], 1)
            self.assertIn("recent_alerts", ce_block)

    def test_snapshot_precompile_zo_and_no_compile_flag(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake_repo = root / "mini_rkt_repo"
            (fake_repo / "lib" / "compiled").mkdir(parents=True)
            (fake_repo / "bots").mkdir(parents=True)
            (fake_repo / "lib" / "bot.rkt").write_text(
                "#lang racket/base\n(provide answer)\n(define answer 42)\n",
                encoding="utf-8",
            )
            (fake_repo / "lib" / "compiled" / "stale_rkt.zo").write_bytes(b"stale")
            (fake_repo / "bots" / "Mothman-Z.rkt").write_text(
                '#lang racket/base\n(require "../lib/bot.rkt")\n(void answer)\n',
                encoding="utf-8",
            )
            snaps_dir = root / "snapshots"

            # 1. precompile=False prunes stale .zo and records compiled_zo_count=0
            m_no = CE.create_repo_snapshot(
                fake_repo, snaps_dir, label="nocomp", explicit_rev_id="rev_nocomp", precompile=False
            )
            s_no = Path(m_no["snapshot_dir"])
            self.assertEqual(m_no["compiled_zo_count"], 0)
            self.assertFalse((s_no / "lib" / "compiled").exists())

            # 2. precompile=True compiles fresh .zo strictly inside snapshot_dir (never inside fake_repo)
            m_yes = CE.create_repo_snapshot(
                fake_repo,
                snaps_dir,
                label="comp",
                explicit_rev_id="rev_comp",
                precompile=True,
                compile_jobs=2,
                clean_compile=True,
            )
            s_yes = Path(m_yes["snapshot_dir"])
            meta_doc = json.loads((s_yes / ".snapshot_meta.json").read_text(encoding="utf-8"))
            self.assertGreaterEqual(meta_doc["compiled_zo_count"], 2)
            self.assertFalse((s_yes / "lib" / "compiled" / "stale_rkt.zo").exists())
            self.assertTrue((s_yes / "bots" / "compiled" / "Mothman-Z_rkt.zo").is_file())
            self.assertTrue((s_yes / "lib" / "compiled" / "bot_rkt.zo").is_file())
            # Source repo must NOT receive any new compiled files
            self.assertFalse((fake_repo / "bots" / "compiled").exists())
            self.assertFalse((fake_repo / "lib" / "compiled" / "bot_rkt.zo").exists())

    def test_container_error_retry_and_infra_error_exclusion(self) -> None:
        # 1. parse_match_log_telemetry must NOT treat ContainerError/Error as a bot crash
        self.assertEqual(
            CE.parse_match_log_telemetry(None, {"raw_result": "ContainerError"})["crashes"], 0
        )
        self.assertEqual(
            CE.parse_match_log_telemetry(None, {"raw_result": "Error"})["crashes"], 0
        )
        self.assertEqual(
            CE.parse_match_log_telemetry(None, {"raw_result": "Player1Crash"})["crashes"], 1
        )

        # 2. Direct classifier checks
        self.assertTrue(
            CE.is_infra_container_error({
                "raw_result": "ContainerError",
                "duration_sec": 0.0,
                "replay_path": "",
                "score_missing": True,
                "crashes": 0,
            })
        )
        self.assertTrue(
            CE.is_infra_container_error({
                "raw_result": "InfraError",
                "duration_sec": 0.0,
                "crashes": 0,
            })
        )
        self.assertTrue(
            CE.is_infra_container_error({
                "raw_result": "",
                "duration_sec": 0.0,
                "game_score": 0.0,
                "replay_path": "",
                "score_missing": True,
                "crashes": 0,
            })
        )
        self.assertFalse(
            CE.is_infra_container_error({
                "raw_result": "Player2Crash",
                "duration_sec": 0.0,
                "replay_path": "",
                "score_missing": True,
                "crashes": 0,
            })
        )
        self.assertFalse(
            CE.is_infra_container_error({
                "raw_result": "Player2TimeOut",
                "duration_sec": 0.0,
                "replay_path": "",
                "score_missing": True,
                "crashes": 0,
            })
        )
        self.assertFalse(
            CE.is_infra_container_error({
                "raw_result": "Player1Crash",
                "duration_sec": 0.0,
                "replay_path": "",
                "score_missing": True,
                "crashes": 1,
            })
        )

        # 3. End-to-end EvalDaemon retry + infra_error exclusion (never inserts bogus loss/GS=0.0)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            arena_dir, canary = _make_synthetic_arena(root, num_core=6, num_unseen=0)
            fake_repo = _make_fake_repo(root)
            state_dir = root / "continuous_eval"
            snaps_dir = root / "snapshots"
            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            enq = CE.enqueue_revision(
                conn=conn,
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                label="infra_retry_test",
                tiers_spec="tier1_sentinel",
                canary_opponents=canary,
            )
            rev_id = enq["rev_id"]
            # Keep exactly 3 deterministic ladder items (one per behavior path)
            kept_rows = conn.execute(
                "SELECT id, opponent FROM ladder_queue WHERE rev_id = ? AND cohort = 'core' ORDER BY id ASC LIMIT 3",
                (rev_id,),
            ).fetchall()
            kept_ids = [int(r["id"]) for r in kept_rows]
            with conn:
                conn.execute(
                    f"DELETE FROM ladder_queue WHERE rev_id = ? AND id NOT IN ({','.join('?' for _ in kept_ids)})",
                    [rev_id, *kept_ids],
                )
            transient_id, persistent_id, crash_id = kept_ids
            seen_attempts: dict[int, list[int]] = {qid: [] for qid in kept_ids}

            def mock_runner(item: dict[str, Any], _rev_meta: dict[str, Any], _wa: Path) -> dict[str, Any]:
                qid = int(item["id"])
                att = int(item["attempts"])
                seen_attempts[qid].append(att)
                base = {
                    "rev_id": item["rev_id"],
                    "queue_id": qid,
                    "tier": item["tier"],
                    "bot": item["bot"],
                    "our_race": CE.normalize_race_full("", item["bot"]),
                    "opponent": item["p2_alias"] or item["opponent"],
                    "opp_cohort": item["cohort"],
                    "map_name": item["map_name"],
                    "random_seed": item["random_seed"],
                    "trade_ratio": 0.0,
                    "step_avg_ms": 10.0,
                    "step_p95_ms": 18.0,
                    "wire_rejects": 0,
                    "self_cancel": 0,
                    "arbiter_error": 0,
                    "own_retreat_ticks": 0,
                    "grm_flag": 0,
                    "apm_p0_drops": 0,
                    "apm_p1_drops": 0,
                    "supply_block_pct": 0.0,
                    "w6_workers": None,
                    "finished_at": CE.utc_now_iso(),
                }
                if qid == transient_id:
                    if att < 3:
                        return {
                            **base,
                            "result": "loss",
                            "state_result": "loss",
                            "raw_result": "ContainerError",
                            "score_missing": True,
                            "game_score": 0.0,
                            "duration_sec": 0.0,
                            "crashes": 0,
                            "replay_path": "",
                        }
                    return {
                        **base,
                        "result": "win",
                        "state_result": "win",
                        "raw_result": "Player1Win",
                        "score_missing": False,
                        "game_score": 91.5,
                        "trade_ratio": 2.1,
                        "duration_sec": 410.0,
                        "crashes": 0,
                        "replay_path": "/tmp/transient_ok.SC2Replay",
                    }
                if qid == persistent_id:
                    return {
                        **base,
                        "result": "loss",
                        "state_result": "loss",
                        "raw_result": "",
                        "score_missing": True,
                        "game_score": 0.0,
                        "duration_sec": 0.0,
                        "crashes": 0,
                        "replay_path": "",
                    }
                # Legitimate Player1Crash on attempt 1: must NOT be skipped or retried
                return {
                    **base,
                    "result": "loss",
                    "state_result": "loss",
                    "raw_result": "Player1Crash",
                    "score_missing": True,
                    "game_score": None,
                    "duration_sec": 0.0,
                    "crashes": 1,
                    "replay_path": "",
                }

            daemon = CE.EvalDaemon(
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                ladder_workers=1,
                tactics_workers=0,
                max_total_sc2=4,
                poll_sec=0.05,
                once=True,
                ladder_runner=mock_runner,
                active_sc2_counter=lambda: 0,
            )
            daemon.run_forever(write_pid=False)
            daemon.close()

            self.assertEqual(seen_attempts[transient_id], [1, 2, 3])
            self.assertEqual(seen_attempts[persistent_id], [1, 2, 3])
            self.assertEqual(seen_attempts[crash_id], [1])

            q_state = {
                int(r["id"]): (r["status"], int(r["attempts"]))
                for r in conn.execute(
                    "SELECT id, status, attempts FROM ladder_queue WHERE rev_id = ?",
                    (rev_id,),
                ).fetchall()
            }
            self.assertEqual(q_state[transient_id], ("done", 3))
            self.assertEqual(q_state[persistent_id], ("infra_error", 3))
            self.assertEqual(q_state[crash_id], ("done", 1))

            res_rows = [
                dict(r)
                for r in conn.execute(
                    "SELECT * FROM ladder_results WHERE rev_id = ? ORDER BY queue_id ASC",
                    (rev_id,),
                ).fetchall()
            ]
            # Only transient (win) and real crash (loss) are recorded; persistent infra_error has ZERO rows!
            self.assertEqual([int(r["queue_id"]) for r in res_rows], [transient_id, crash_id])
            self.assertEqual(res_rows[0]["result"], "win")
            self.assertAlmostEqual(res_rows[0]["game_score"], 91.5, places=2)
            self.assertEqual(res_rows[1]["result"], "loss")
            self.assertEqual(res_rows[1]["crashes"], 1)

            rev_status = conn.execute(
                "SELECT status FROM revisions WHERE rev_id = ?", (rev_id,)
            ).fetchone()["status"]
            self.assertEqual(rev_status, "completed")

            status_doc = CE.build_status_payload(conn, state_dir, rev_id=rev_id)
            self.assertEqual(status_doc["ladder_tiers"]["tier1_sentinel"].get("infra_error"), 1)
            alerts = CE.build_alerts_payload(conn, rev_id=rev_id)["alerts"]
            self.assertEqual(len(alerts), 1)
            self.assertEqual(alerts[0]["kind"], "hard_fault")
            self.assertEqual(alerts[0]["metric"], "crashes")
            conn.close()

    def test_frame0_perf_fault_suppression(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            conn = CE.open_db(Path(td) / "eval_stream.sqlite")
            try:
                now = CE.utc_now_iso()
                with conn:
                    conn.execute(
                        "INSERT INTO revisions (rev_id, label, status, created_at) "
                        "VALUES ('perf_rev', 'perf', 'active', ?)",
                        (now,),
                    )

                def _make_row(opp: str, dur: float, p95: float, raw_res: str) -> dict[str, Any]:
                    return {
                        "rev_id": "perf_rev",
                        "bot": "Mothman-P",
                        "our_race": "Protoss",
                        "opponent": opp,
                        "map_name": "SynthMap_01",
                        "duration_sec": dur,
                        "step_p95_ms": p95,
                        "raw_result": raw_res,
                        "crashes": 0,
                        "wire_rejects": 0,
                        "self_cancel": 0,
                        "arbiter_error": 0,
                    }

                # Must suppress: duration_sec < 30.0 (frame-0 spike) and Player2Crash/Player2TimeOut
                with conn:
                    f1 = CE.evaluate_ladder_alerts(
                        conn, "perf_rev", latest_row=_make_row("Opp_Frame0", 0.0, 160.07, "Player2Crash")
                    )
                    f2 = CE.evaluate_ladder_alerts(
                        conn, "perf_rev", latest_row=_make_row("Opp_Short", 12.5, 88.0, "Player1Win")
                    )
                    f3 = CE.evaluate_ladder_alerts(
                        conn, "perf_rev", latest_row=_make_row("Opp_P2Crash", 180.0, 72.0, "Player2Crash")
                    )
                    f4 = CE.evaluate_ladder_alerts(
                        conn, "perf_rev", latest_row=_make_row("Opp_P2TO", 95.0, 64.0, "Player2TimeOut")
                    )
                self.assertEqual(f1, [])
                self.assertEqual(f2, [])
                self.assertEqual(f3, [])
                self.assertEqual(f4, [])

                # Must fire: genuine >= 30.0s match without opponent crash/timeout
                with conn:
                    f_warn = CE.evaluate_ladder_alerts(
                        conn, "perf_rev", latest_row=_make_row("Opp_Warn", 30.0, 48.5, "Player1Win")
                    )
                    f_crit = CE.evaluate_ladder_alerts(
                        conn, "perf_rev", latest_row=_make_row("Opp_Crit", 420.0, 65.2, "Player1Win")
                    )
                self.assertEqual(len(f_warn), 1)
                self.assertEqual(f_warn[0]["kind"], "perf_fault")
                self.assertEqual(f_warn[0]["severity"], "warning")
                self.assertEqual(len(f_crit), 1)
                self.assertEqual(f_crit[0]["kind"], "perf_fault")
                self.assertEqual(f_crit[0]["severity"], "critical")
            finally:
                conn.close()

    def test_verc_78_breakdown_in_report_json_and_text(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            conn = CE.open_db(Path(td) / "eval_stream.sqlite")
            try:
                now = CE.utc_now_iso()
                with conn:
                    conn.execute(
                        "INSERT INTO revisions (rev_id, label, status, created_at) "
                        "VALUES ('base_v', 'Base', 'baseline', ?)",
                        (now,),
                    )
                    conn.execute(
                        "INSERT INTO revisions (rev_id, label, baseline_rev_id, status, created_at) "
                        "VALUES ('cand_v', 'Cand', 'base_v', 'active', ?)",
                        (now,),
                    )
                    conn.execute(
                        "INSERT INTO revisions (rev_id, label, status, created_at) "
                        "VALUES ('macro_only', 'MacroOnly', 'completed', ?)",
                        (now,),
                    )

                    def _ins(
                        rev: str,
                        bot: str,
                        race: str,
                        opp: str,
                        cohort: str,
                        res: str,
                        gs: float,
                        own_ret: int = 0,
                        grm: int = 0,
                    ) -> None:
                        conn.execute(
                            """
                            INSERT INTO ladder_results
                                (rev_id, tier, bot, our_race, opponent, opp_cohort,
                                 result, state_result, game_score, trade_ratio, duration_sec,
                                 own_retreat_ticks, grm_flag, finished_at)
                            VALUES (?, 'tier2_full84', ?, ?, ?, ?, ?, ?, ?, 1.5, 420.0, ?, ?, ?)
                            """,
                            (rev, bot, race, opp, cohort, res, res, gs, own_ret, grm, now),
                        )

                    # Baseline: 1 macro + 3 Version C matches (one per race)
                    _ins("base_v", "Mothman-T", "Terran", "Opp_01", "core", "win", 80.0)
                    _ins("base_v", "Mothman-TC", "Terran", "Opp_01", "cheese_radar", "win", 70.0)
                    _ins("base_v", "Mothman-PC", "Protoss", "Opp_01", "cheese_radar", "loss", 40.0)
                    _ins("base_v", "Mothman-ZC", "Zerg", "Opp_01", "cheese_radar", "win", 60.0)

                    # Candidate: 2 macro matches + 4 Version C matches (2 TC, 1 PC, 1 ZC)
                    _ins("cand_v", "Mothman-T", "Terran", "Opp_01", "core", "win", 85.0)
                    _ins("cand_v", "Mothman-Z", "Zerg", "Opp_02", "unseen", "win", 90.0)
                    _ins("cand_v", "Mothman-TC", "Terran", "Opp_01", "cheese_radar", "win", 80.0, own_ret=1)
                    _ins("cand_v", "Mothman-TC", "Terran", "Opp_02", "cheese_radar", "loss", 50.0, own_ret=2)
                    _ins("cand_v", "Mothman-PC", "Protoss", "Opp_01", "cheese_radar", "win", 70.0, grm=1)
                    _ins("cand_v", "Mothman-ZC", "Zerg", "Opp_01", "cheese_radar", "tie", 60.0)

                    # Macro-only revision (no Version C matches)
                    _ins("macro_only", "Mothman-Z", "Zerg", "Opp_01", "core", "win", 88.0)

                rep = CE.build_report_payload(conn, rev_id="cand_v")
                # Macro breakdown strictly excludes Version C matches
                self.assertEqual(rep["ladder_breakdown"]["ALL"]["n"], 2)
                self.assertEqual(rep["ladder_breakdown"]["EXT_T"]["n"], 1)

                vbd = rep["verc_breakdown"]
                self.assertEqual(set(vbd.keys()), {"VERC_78", "VERC_T", "VERC_P", "VERC_Z"})
                self.assertEqual(vbd["VERC_78"]["n"], 4)
                self.assertEqual(vbd["VERC_78"]["wins"], 2)
                self.assertEqual(vbd["VERC_78"]["losses"], 1)
                self.assertEqual(vbd["VERC_78"]["ties"], 1)
                self.assertAlmostEqual(vbd["VERC_78"]["mean_gs"], 65.0, places=2)
                # Matched pairs vs base_v: TC Opp_01 (+10), PC Opp_01 (+30), ZC Opp_01 (0) -> avg +13.33
                self.assertEqual(vbd["VERC_78"]["matched_n"], 3)
                self.assertAlmostEqual(vbd["VERC_78"]["delta_gs"], 13.33, places=2)
                self.assertEqual(vbd["VERC_78"]["own_retreat_ticks"], 3)
                self.assertAlmostEqual(vbd["VERC_78"]["grm_rate_pct"], 25.0, places=1)

                self.assertEqual(vbd["VERC_T"]["n"], 2)
                self.assertEqual(vbd["VERC_T"]["wins"], 1)
                self.assertEqual(vbd["VERC_T"]["losses"], 1)
                self.assertAlmostEqual(vbd["VERC_T"]["delta_gs"], 10.0, places=2)
                self.assertEqual(vbd["VERC_P"]["n"], 1)
                self.assertAlmostEqual(vbd["VERC_P"]["delta_gs"], 30.0, places=2)
                self.assertEqual(vbd["VERC_Z"]["n"], 1)
                self.assertEqual(vbd["VERC_Z"]["ties"], 1)
                self.assertAlmostEqual(vbd["VERC_Z"]["delta_gs"], 0.0, places=2)

                txt = CE.format_report_text(rep)
                self.assertIn("VERC_78", txt)
                self.assertIn("VERC_T", txt)
                self.assertIn("VERC_P", txt)
                self.assertIn("VERC_Z", txt)
                # VERC_78 must appear directly below the macro table (after UNSEEN)
                self.assertLess(txt.index("UNSEEN"), txt.index("VERC_78"))
                self.assertLess(txt.index("VERC_78"), txt.index("VERC_T"))
                self.assertLess(txt.index("VERC_T"), txt.index("VERC_P"))
                self.assertLess(txt.index("VERC_P"), txt.index("VERC_Z"))

                # Macro-only revision omits VERC rows cleanly
                rep_macro = CE.build_report_payload(conn, rev_id="macro_only")
                self.assertEqual(rep_macro["verc_breakdown"], {})
                txt_macro = CE.format_report_text(rep_macro)
                self.assertNotIn("VERC_78", txt_macro)
            finally:
                conn.close()

    def test_thermal_defaults_nice_wrapper_stagger_and_host_loadavg_filter(self) -> None:
        # 1. Verify thermal/timeout defaults
        self.assertEqual(CE.DEFAULT_TIMEOUT_SEC, 720)
        self.assertEqual(CE.DEFAULT_LADDER_WORKERS, 4)
        self.assertEqual(CE.DEFAULT_TACTICS_WORKERS, 1)
        self.assertEqual(CE.DEFAULT_MAX_TOTAL_SC2, 6)
        self.assertEqual(CE.DEFAULT_NICE_LEVEL, 10)
        self.assertGreaterEqual(CE.DEFAULT_WORKER_STAGGER_SEC, 8.0)
        self.assertLessEqual(CE.DEFAULT_WORKER_STAGGER_SEC, 10.0)

        # 2. Verify nice -n 10 wrapper
        wrapped = CE.wrap_with_nice(["python3", "script.py"], nice_level=10)
        if CE.shutil.which("nice"):
            self.assertEqual(wrapped[1:3], ["-n", "10"])
            self.assertEqual(wrapped[3:], ["python3", "script.py"])
        self.assertEqual(CE.wrap_with_nice(["python3", "script.py"], nice_level=0), ["python3", "script.py"])

        # 3. Verify safe ALTER TABLE migration on legacy DB missing host_loadavg & tactics_results.tier
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            legacy_db = root / "legacy.sqlite"
            raw_conn = CE.sqlite3.connect(str(legacy_db))
            with raw_conn:
                raw_conn.executescript(
                    """
                    CREATE TABLE revisions (
                        rev_id TEXT PRIMARY KEY, label TEXT NOT NULL, jj_change_id TEXT,
                        commit_id TEXT, snapshot_dir TEXT, baseline_rev_id TEXT,
                        status TEXT NOT NULL DEFAULT 'active', created_at TEXT NOT NULL, superseded_at TEXT
                    );
                    CREATE TABLE ladder_results (
                        id INTEGER PRIMARY KEY AUTOINCREMENT, rev_id TEXT NOT NULL, queue_id INTEGER,
                        tier TEXT NOT NULL DEFAULT '', bot TEXT NOT NULL, our_race TEXT NOT NULL,
                        opponent TEXT NOT NULL, opp_cohort TEXT NOT NULL DEFAULT 'core',
                        map_name TEXT NOT NULL DEFAULT '', random_seed INTEGER NOT NULL DEFAULT 0,
                        result TEXT NOT NULL DEFAULT 'tie', state_result TEXT NOT NULL DEFAULT 'tie',
                        game_score REAL, trade_ratio REAL, duration_sec REAL, step_avg_ms REAL,
                        step_p95_ms REAL, crashes INTEGER NOT NULL DEFAULT 0,
                        wire_rejects INTEGER NOT NULL DEFAULT 0, self_cancel INTEGER NOT NULL DEFAULT 0,
                        arbiter_error INTEGER NOT NULL DEFAULT 0, own_retreat_ticks INTEGER NOT NULL DEFAULT 0,
                        grm_flag INTEGER NOT NULL DEFAULT 0, apm_p0_drops INTEGER NOT NULL DEFAULT 0,
                        apm_p1_drops INTEGER NOT NULL DEFAULT 0, supply_block_pct REAL, w6_workers INTEGER,
                        replay_path TEXT DEFAULT '', log_path TEXT DEFAULT '', finished_at TEXT NOT NULL
                    );
                    CREATE TABLE tactics_results (
                        id INTEGER PRIMARY KEY AUTOINCREMENT, rev_id TEXT NOT NULL,
                        opponent_mode TEXT NOT NULL, scenario_id TEXT NOT NULL,
                        category TEXT NOT NULL DEFAULT '', terrain TEXT NOT NULL DEFAULT '',
                        race TEXT NOT NULL DEFAULT '', enemy_race TEXT NOT NULL DEFAULT '',
                        passed INTEGER NOT NULL DEFAULT 0, trade_ratio REAL, win_margin REAL,
                        our_surviving_val REAL, enemy_surviving_val REAL, elapsed_frames INTEGER,
                        step_p95_ms REAL, finished_at TEXT NOT NULL,
                        UNIQUE(rev_id, opponent_mode, scenario_id)
                    );
                    INSERT INTO revisions (rev_id, label, status, created_at)
                        VALUES ('old_rev', 'old', 'completed', '2026-11-28T00:00:00Z');
                    INSERT INTO ladder_results (rev_id, bot, our_race, opponent, result, state_result, finished_at)
                        VALUES ('old_rev', 'Mothman-Z', 'Zerg', 'Opp_01', 'win', 'win', '2026-11-28T00:00:00Z');
                    """
                )
            raw_conn.close()

            conn = CE.open_db(legacy_db)
            try:
                lr_cols = {r["name"] for r in conn.execute("PRAGMA table_info(ladder_results)").fetchall()}
                tr_cols = {r["name"] for r in conn.execute("PRAGMA table_info(tactics_results)").fetchall()}
                self.assertIn("host_loadavg", lr_cols)
                self.assertIn("tier", tr_cols)
                cnt = conn.execute("SELECT COUNT(*) AS c FROM ladder_results WHERE rev_id='old_rev'").fetchone()["c"]
                self.assertEqual(cnt, 1)

                # 4. Verify host_loadavg > 20.0 suppresses perf_fault while <= 20.0 still fires
                with conn:
                    suppressed = CE.evaluate_ladder_alerts(
                        conn,
                        "old_rev",
                        latest_row={
                            "rev_id": "old_rev",
                            "bot": "Mothman-T",
                            "our_race": "Terran",
                            "opponent": "Opp_HighLoad",
                            "map_name": "SynthMap_01",
                            "duration_sec": 480.0,
                            "step_p95_ms": 58.0,
                            "raw_result": "Player1Win",
                            "host_loadavg": 24.5,
                            "crashes": 0,
                            "wire_rejects": 0,
                            "self_cancel": 0,
                            "arbiter_error": 0,
                        },
                    )
                    fired = CE.evaluate_ladder_alerts(
                        conn,
                        "old_rev",
                        latest_row={
                            "rev_id": "old_rev",
                            "bot": "Mothman-T",
                            "our_race": "Terran",
                            "opponent": "Opp_QuietHost",
                            "map_name": "SynthMap_01",
                            "duration_sec": 480.0,
                            "step_p95_ms": 58.0,
                            "raw_result": "Player1Win",
                            "host_loadavg": 14.2,
                            "crashes": 0,
                            "wire_rejects": 0,
                            "self_cancel": 0,
                            "arbiter_error": 0,
                        },
                    )
                self.assertEqual(suppressed, [])
                self.assertEqual(len(fired), 1)
                self.assertEqual(fired[0]["kind"], "perf_fault")
            finally:
                conn.close()

            # 5. Verify worker initial stagger delays slot 1 behind slot 0
            arena_dir, canary = _make_synthetic_arena(root, num_core=6, num_unseen=0)
            fake_repo = _make_fake_repo(root)
            state_dir = root / "stagger_ce"
            snaps_dir = root / "stagger_snaps"
            sconn = CE.open_db(state_dir / "eval_stream.sqlite")
            enq = CE.enqueue_revision(
                conn=sconn,
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                label="stagger",
                tiers_spec="tier1_sentinel",
                canary_opponents=canary,
            )
            rev_id = enq["rev_id"]
            keep2 = [
                int(r["id"])
                for r in sconn.execute(
                    "SELECT id FROM ladder_queue WHERE rev_id = ? ORDER BY id ASC LIMIT 2", (rev_id,)
                ).fetchall()
            ]
            with sconn:
                sconn.execute(
                    f"DELETE FROM ladder_queue WHERE rev_id = ? AND id NOT IN ({','.join('?' for _ in keep2)})",
                    [rev_id, *keep2],
                )
            sconn.close()

            launch_times: list[float] = []
            lock = threading.Lock()

            def slow_mock_runner(item: dict[str, Any], _rm: dict[str, Any], _wa: Path) -> dict[str, Any]:
                with lock:
                    launch_times.append(time.monotonic())
                time.sleep(0.18)
                return {
                    "rev_id": item["rev_id"],
                    "queue_id": item["id"],
                    "tier": item["tier"],
                    "bot": item["bot"],
                    "our_race": CE.normalize_race_full("", item["bot"]),
                    "opponent": item["p2_alias"] or item["opponent"],
                    "opp_cohort": item["cohort"],
                    "map_name": item["map_name"],
                    "random_seed": item["random_seed"],
                    "result": "win",
                    "state_result": "win",
                    "game_score": 85.0,
                    "trade_ratio": 1.6,
                    "duration_sec": 360.0,
                    "step_avg_ms": 12.0,
                    "step_p95_ms": 20.0,
                    "host_loadavg": 8.5,
                    "finished_at": CE.utc_now_iso(),
                }

            daemon = CE.EvalDaemon(
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                ladder_workers=2,
                tactics_workers=0,
                max_total_sc2=4,
                poll_sec=0.05,
                worker_stagger_sec=0.12,
                once=True,
                ladder_runner=slow_mock_runner,
                active_sc2_counter=lambda: 0,
            )
            daemon.run_forever(write_pid=False)
            daemon.close()
            self.assertEqual(len(launch_times), 2)
            self.assertGreaterEqual(launch_times[1] - launch_times[0], 0.09)

    def test_tactics_trade_cap_noise_suppression_and_non_overlapping_tier2(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake_repo = _make_fake_repo(root)
            (fake_repo / "tools").mkdir(parents=True, exist_ok=True)
            catalog_scenarios = [
                {"id": f"core_{i}", "fast_core": True, "category": "kiting-concave"}
                for i in range(1, 5)
            ] + [
                {"id": f"ext_{i}", "fast_core": False, "category": "spellcasters"}
                for i in range(1, 7)
            ]
            (fake_repo / "tools" / "arena-scenarios.json").write_text(
                json.dumps({"scenarios": catalog_scenarios}, indent=2) + "\n",
                encoding="utf-8",
            )

            conn = CE.open_db(root / "eval.sqlite")
            try:
                now = CE.utc_now_iso()
                with conn:
                    conn.execute(
                        "INSERT INTO revisions (rev_id, label, status, created_at) "
                        "VALUES ('t_base', 'Base', 'baseline', ?)",
                        (now,),
                    )
                    conn.execute(
                        "INSERT INTO revisions (rev_id, label, baseline_rev_id, status, created_at) "
                        "VALUES ('t_cand', 'Cand', 't_base', 'active', ?)",
                        (now,),
                    )
                    # Enqueue tier1_core_dummy + 2 shards of tier2_all_dummy
                    conn.execute(
                        "INSERT INTO tactics_queue (rev_id, tier, priority, suite, opponent_mode, shard_index, shard_count, status) "
                        "VALUES ('t_cand', 'tier1_core_dummy', 15, 'core', 'dummy', 0, 1, 'done')"
                    )
                    for sidx in range(2):
                        conn.execute(
                            "INSERT INTO tactics_queue (rev_id, tier, priority, suite, opponent_mode, shard_index, shard_count, status) "
                            "VALUES ('t_cand', 'tier2_all_dummy', 25, 'all', 'dummy', ?, 2, 'queued')",
                            (sidx,),
                        )

                    # Seed baseline scenarios
                    for sid, tr in (
                        ("s_zero_loss_win", 99.0),
                        ("s_zero_loss_hi", 99.0),
                        ("s_real_margin_drop", 99.0),
                        ("s_pass_to_fail", 2.0),
                    ):
                        CE.upsert_tactics_result(
                            conn,
                            {
                                "rev_id": "t_base",
                                "opponent_mode": "dummy",
                                "scenario_id": sid,
                                "tier": "tier1_core_dummy",
                                "category": "kiting-concave",
                                "terrain": "open",
                                "race": "Zerg",
                                "enemy_race": "Terran",
                                "passed": 1,
                                "trade_ratio": tr,
                                "win_margin": 400.0,
                                "our_surviving_val": 700.0,
                                "enemy_surviving_val": 0.0,
                                "elapsed_frames": 200,
                                "step_p95_ms": 15.0,
                                "finished_at": now,
                            },
                        )

                    # 1. Non-overlapping tier2_all_dummy skips all fast_core AND already-done scenarios
                    CE.upsert_tactics_result(
                        conn,
                        {
                            "rev_id": "t_cand",
                            "opponent_mode": "dummy",
                            "scenario_id": "core_1",
                            "tier": "tier1_core_dummy",
                            "category": "kiting-concave",
                            "terrain": "open",
                            "race": "Zerg",
                            "enemy_race": "Terran",
                            "passed": 1,
                            "trade_ratio": 12.0,
                            "win_margin": 500.0,
                            "our_surviving_val": 600.0,
                            "enemy_surviving_val": 0.0,
                            "elapsed_frames": 180,
                            "step_p95_ms": 12.0,
                            "finished_at": now,
                        },
                    )
                    CE.upsert_tactics_result(
                        conn,
                        {
                            "rev_id": "t_cand",
                            "opponent_mode": "dummy",
                            "scenario_id": "ext_2",
                            "tier": "tier2_all_dummy",
                            "category": "spellcasters",
                            "terrain": "open",
                            "race": "Zerg",
                            "enemy_race": "Terran",
                            "passed": 1,
                            "trade_ratio": 3.0,
                            "win_margin": 300.0,
                            "our_surviving_val": 400.0,
                            "enemy_surviving_val": 0.0,
                            "elapsed_frames": 220,
                            "step_p95_ms": 14.0,
                            "finished_at": now,
                        },
                    )

                    # Attempting tier2 overwrite of existing tier1_core_dummy row MUST be rejected
                    overwritten = CE.upsert_tactics_result(
                        conn,
                        {
                            "rev_id": "t_cand",
                            "opponent_mode": "dummy",
                            "scenario_id": "core_1",
                            "tier": "tier2_all_dummy",
                            "category": "kiting-concave",
                            "terrain": "open",
                            "race": "Zerg",
                            "enemy_race": "Terran",
                            "passed": 0,
                            "trade_ratio": 0.5,
                            "win_margin": -200.0,
                            "our_surviving_val": 100.0,
                            "enemy_surviving_val": 300.0,
                            "elapsed_frames": 240,
                            "step_p95_ms": 15.0,
                            "finished_at": now,
                        },
                        preserve_tier1=True,
                    )
                    self.assertFalse(overwritten)
                    core1_row = dict(
                        conn.execute(
                            "SELECT * FROM tactics_results WHERE rev_id='t_cand' AND scenario_id='core_1'"
                        ).fetchone()
                    )
                    self.assertEqual(core1_row["passed"], 1)
                    self.assertEqual(core1_row["tier"], "tier1_core_dummy")
                    self.assertAlmostEqual(core1_row["trade_ratio"], 12.0, places=2)

                s0 = CE.select_tactics_shard_scenario_ids(
                    conn,
                    fake_repo,
                    "t_cand",
                    {"tier": "tier2_all_dummy", "opponent_mode": "dummy", "shard_index": 0, "shard_count": 2},
                )
                s1 = CE.select_tactics_shard_scenario_ids(
                    conn,
                    fake_repo,
                    "t_cand",
                    {"tier": "tier2_all_dummy", "opponent_mode": "dummy", "shard_index": 1, "shard_count": 2},
                )
                self.assertEqual(s0, ["ext_1", "ext_3", "ext_5"])
                self.assertEqual(s1, ["ext_4", "ext_6"])  # ext_2 already completed -> skipped; ZERO core_*!

                # 2. Trade cap & noise-free alerts (99.0 -> 3.75 and 99.0 -> 15.0 wins produce ZERO alerts)
                def _stream_t(sid: str, passed: int, tr: float) -> list[dict[str, Any]]:
                    row = {
                        "rev_id": "t_cand",
                        "opponent_mode": "dummy",
                        "scenario_id": sid,
                        "tier": "tier1_core_dummy",
                        "category": "kiting-concave",
                        "terrain": "open",
                        "race": "Zerg",
                        "enemy_race": "Terran",
                        "passed": passed,
                        "trade_ratio": tr,
                        "win_margin": 300.0 if passed else -200.0,
                        "our_surviving_val": 500.0,
                        "enemy_surviving_val": 0.0 if passed else 300.0,
                        "elapsed_frames": 200,
                        "step_p95_ms": 14.0,
                        "finished_at": now,
                    }
                    with conn:
                        CE.upsert_tactics_result(conn, row)
                        return CE.evaluate_tactics_alerts(conn, "t_cand", latest_row=row)

                self.assertEqual(_stream_t("s_zero_loss_win", 1, 3.75), [])
                self.assertEqual(_stream_t("s_zero_loss_hi", 1, 15.0), [])

                # Real narrow-margin drop (99.0 capped to 10.0 -> 1.2) fires WARNING only (never CRITICAL)
                drop_alerts = _stream_t("s_real_margin_drop", 1, 1.2)
                self.assertEqual(len(drop_alerts), 1)
                self.assertEqual(drop_alerts[0]["kind"], "tactics_trade_drop")
                self.assertEqual(drop_alerts[0]["severity"], "warning")
                self.assertAlmostEqual(drop_alerts[0]["baseline_value"], 10.0, places=2)
                self.assertAlmostEqual(drop_alerts[0]["rev_value"], 1.2, places=2)

                # PASS -> FAIL flip fires CRITICAL tactics_flip + WARNING tactics_trade_drop
                flip_alerts = _stream_t("s_pass_to_fail", 0, 0.8)
                by_kind = {a["kind"]: a for a in flip_alerts}
                self.assertEqual(by_kind["tactics_flip"]["severity"], "critical")
                self.assertEqual(by_kind["tactics_trade_drop"]["severity"], "warning")

                # Report top_regressed_scenarios also suppresses 99.0 -> 3.75 noise
                rep = CE.build_report_payload(conn, rev_id="t_cand")
                reg_ids = {s["scenario_id"] for s in rep["top_regressed_scenarios"]}
                self.assertNotIn("s_zero_loss_win", reg_ids)
                self.assertNotIn("s_zero_loss_hi", reg_ids)
                self.assertIn("s_pass_to_fail", reg_ids)
                self.assertIn("s_real_margin_drop", reg_ids)
            finally:
                conn.close()

    def test_export_run_all84_and_latest_milestones_json(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            arena_dir, canary = _make_synthetic_arena(root, num_core=6, num_unseen=2)
            fake_repo = _make_fake_repo(root)
            state_dir = root / "continuous_eval"
            snaps_dir = root / "snapshots"
            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            try:
                now = CE.utc_now_iso()
                rev_id = "l89c_export_abc12345"
                with conn:
                    conn.execute(
                        "INSERT INTO revisions (rev_id, label, commit_id, status, created_at) "
                        "VALUES (?, 'l89c_ship', 'abc12345', 'active', ?)",
                        (rev_id, now),
                    )
                    # Enqueue minimal queue entries across all 6 milestone tiers
                    conn.execute(
                        "INSERT INTO ladder_queue (rev_id, tier, priority, bot, opponent, map_name, random_seed, cohort, status, finished_at) "
                        "VALUES (?, 'tier1_sentinel', 10, 'Mothman-Z', 'SynthBot_01', 'SynthMap_01', 111, 'core', 'done', ?)",
                        (rev_id, now),
                    )
                    q1_id = int(conn.execute("SELECT last_insert_rowid()").fetchone()[0])
                    conn.execute(
                        "INSERT INTO ladder_queue (rev_id, tier, priority, bot, opponent, map_name, random_seed, cohort, status) "
                        "VALUES (?, 'tier2_full84', 20, 'Mothman-T', 'SynthBot_07', 'SynthMap_02', 222, 'unseen', 'queued')",
                        (rev_id,),
                    )
                    q2_id = int(conn.execute("SELECT last_insert_rowid()").fetchone()[0])
                    conn.execute(
                        "INSERT INTO ladder_queue (rev_id, tier, priority, bot, opponent, map_name, random_seed, cohort, status, finished_at) "
                        "VALUES (?, 'tier3_multiseed', 30, 'Mothman-ZC', 'SynthBot_01', 'SynthMap_01', 333, 'cheese_radar', 'done', ?)",
                        (rev_id, now),
                    )
                    q3_id = int(conn.execute("SELECT last_insert_rowid()").fetchone()[0])
                    conn.execute(
                        "INSERT INTO tactics_queue (rev_id, tier, priority, suite, opponent_mode, shard_index, shard_count, status, finished_at) "
                        "VALUES (?, 'tier1_core_dummy', 15, 'core', 'dummy', 0, 1, 'done', ?)",
                        (rev_id, now),
                    )
                    conn.execute(
                        "INSERT INTO tactics_queue (rev_id, tier, priority, suite, opponent_mode, shard_index, shard_count, status) "
                        "VALUES (?, 'tier2_all_dummy', 25, 'all', 'dummy', 0, 1, 'queued')",
                        (rev_id,),
                    )
                    conn.execute(
                        "INSERT INTO tactics_queue (rev_id, tier, priority, suite, opponent_mode, shard_index, shard_count, status) "
                        "VALUES (?, 'tier3_core_self', 30, 'core', 'self', 0, 1, 'queued')",
                        (rev_id,),
                    )

                # Create real single-match artifacts (summary.json + replay + logs) for q1 and q2
                def _make_single_run(qid: int, bot1: str, b1r: str, bot2: str, b2r: str, cohort: str, mp: str, outcome: str) -> tuple[Path, Path]:
                    rdir = state_dir / "runs" / f"ce_{rev_id[-16:]}_q{qid}"
                    (rdir / "replays").mkdir(parents=True, exist_ok=True)
                    (rdir / "logs").mkdir(parents=True, exist_ok=True)
                    rp = rdir / "replays" / f"001_{bot1}_vs_{bot2}_{mp}.SC2Replay"
                    lp1 = rdir / "logs" / f"001_{bot1}_vs_{bot2}_{mp}_{bot1}.log"
                    lp2 = rdir / "logs" / f"001_{bot1}_vs_{bot2}_{mp}_{bot2}.log"
                    rp.write_bytes(f"REPLAY-{qid}".encode("utf-8"))
                    lp1.write_text(f"[SCBOT_STATE] q={qid}\n", encoding="utf-8")
                    lp2.write_text(f"opp log q={qid}\n", encoding="utf-8")
                    sdoc = {
                        "run_id": rdir.name,
                        "mothman_mode": "source",
                        "bench_seed": "mothman-v1",
                        "image": "local/arenaclient:test",
                        "max_game_time": 33600,
                        "timeout_sec": 720,
                        "matches": [
                            {
                                "index": 1,
                                "slug": f"001_{bot1}_vs_{bot2}_{mp}",
                                "bot1": bot1,
                                "bot1_race": b1r,
                                "bot2": bot2,
                                "bot2_race": b2r,
                                "bot2_type": "python",
                                "bot2_elo": 1350,
                                "cohort": cohort,
                                "map": mp,
                                "random_seed": 111 * qid,
                                "outcome": outcome,
                                "raw_result": "Player1Win" if outcome == "Win" else "Player2Win",
                                "game_minutes": 8.5,
                                "game_steps": 11424,
                                "wall_sec": 42.0,
                                "bot1_avg_step_ms": 13.5,
                                "exit_code": 0,
                                "timed_out": False,
                                "replay_path": str(rp),
                                "our_log_path": str(lp1),
                                "opp_log_path": str(lp2),
                                "apm_cap_drops": {"by_tier": {"P0": 0, "P1": 2}},
                                "our_telemetry": {"avg_step_ms": 13.5, "p95_step_ms": 22.0},
                            }
                        ],
                    }
                    (rdir / "summary.json").write_text(json.dumps(sdoc, indent=2) + "\n", encoding="utf-8")
                    return rp, lp1

                rp1, lp1 = _make_single_run(q1_id, "Mothman-Z", "Z", "SynthBot_01", "P", "core", "SynthMap_01", "Win")
                rp2, lp2 = _make_single_run(q2_id, "Mothman-T", "T", "SynthBot_07", "Z", "unseen", "SynthMap_02", "Loss")

                with conn:
                    conn.execute(
                        """
                        INSERT INTO ladder_results
                            (rev_id, queue_id, tier, bot, our_race, opponent, opp_cohort, map_name,
                             random_seed, result, state_result, game_score, duration_sec,
                             replay_path, log_path, host_loadavg, finished_at)
                        VALUES (?, ?, 'tier1_sentinel', 'Mothman-Z', 'Zerg', 'SynthBot_01', 'core', 'SynthMap_01',
                                111, 'win', 'win', 92.0, 510.0, ?, ?, 9.4, ?)
                        """,
                        (rev_id, q1_id, str(rp1), str(lp1), now),
                    )
                    # Version C match in tier3_multiseed must NOT be included in default ALL_84 export
                    conn.execute(
                        """
                        INSERT INTO ladder_results
                            (rev_id, queue_id, tier, bot, our_race, opponent, opp_cohort, map_name,
                             random_seed, result, state_result, game_score, duration_sec, finished_at)
                        VALUES (?, ?, 'tier3_multiseed', 'Mothman-ZC', 'Zerg', 'SynthBot_01', 'cheese_radar', 'SynthMap_01',
                                333, 'win', 'win', 88.0, 240.0, ?)
                        """,
                        (rev_id, q3_id, now),
                    )
                # Before tier2_full84 completes: tier1_sentinel + tier1_core_dummy done, all_84_ready=False
                CE.write_live_state_files(conn, state_dir)
                ms_before = json.loads((state_dir / "latest_milestones.json").read_text(encoding="utf-8"))
                self.assertEqual(set(ms_before["milestones"].keys()), set(CE.MILESTONE_ORDER))
                self.assertTrue(ms_before["milestones"]["tier1_sentinel"]["completed"])
                self.assertTrue(ms_before["milestones"]["tier1_core_dummy"]["completed"])
                self.assertFalse(ms_before["milestones"]["tier2_full84"]["completed"])
                self.assertFalse(ms_before["all_84_ready"])

                # Complete tier2_full84 -> all_84_ready flips to True!
                with conn:
                    conn.execute(
                        "UPDATE ladder_queue SET status = 'done', finished_at = ? WHERE id = ?",
                        (now, q2_id),
                    )
                    conn.execute(
                        """
                        INSERT INTO ladder_results
                            (rev_id, queue_id, tier, bot, our_race, opponent, opp_cohort, map_name,
                             random_seed, result, state_result, game_score, duration_sec,
                             replay_path, log_path, host_loadavg, finished_at)
                        VALUES (?, ?, 'tier2_full84', 'Mothman-T', 'Terran', 'SynthBot_07', 'unseen', 'SynthMap_02',
                                222, 'loss', 'loss', 24.0, 510.0, ?, ?, 11.2, ?)
                        """,
                        (rev_id, q2_id, str(rp2), str(lp2), now),
                    )
                CE.write_live_state_files(conn, state_dir)
                ms_after = json.loads((state_dir / "latest_milestones.json").read_text(encoding="utf-8"))
                self.assertTrue(ms_after["milestones"]["tier2_full84"]["completed"])
                self.assertTrue(ms_after["all_84_ready"])
                self.assertIn("tier1_sentinel", ms_after["completed_milestones"])
                self.assertIn("tier2_full84", ms_after["completed_milestones"])
            finally:
                conn.close()

            # Invoke CLI `export-run` and verify standard post-bench-pipeline run layout
            out_dir = root / "runs" / "20261128_120000_l89c_exported"
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                rc = CE.main([
                    "--arena-dir", str(arena_dir),
                    "--state-dir", str(state_dir),
                    "--snapshots-dir", str(snaps_dir),
                    "--repo-dir", str(REPO_ROOT),
                    "export-run",
                    "--rev", rev_id,
                    "--out-dir", str(out_dir),
                    "--json",
                ])
            self.assertEqual(rc, 0)
            exp_meta = json.loads(buf.getvalue())
            self.assertEqual(exp_meta["exported_matches"], 2)
            self.assertEqual(exp_meta["replays_linked"], 2)
            self.assertEqual(exp_meta["logs_linked"], 4)  # 2 our_logs + 2 opp_logs

            self.assertTrue((out_dir / "summary.json").is_file())
            self.assertTrue((out_dir / "results.json").is_file())
            self.assertTrue((out_dir / "summary.txt").is_file())
            sdoc = json.loads((out_dir / "summary.json").read_text(encoding="utf-8"))
            self.assertEqual(sdoc["run_id"], out_dir.name)
            self.assertEqual(sdoc["repo_commit"], "abc12345")
            self.assertEqual(sdoc["totals"]["matches"], 2)
            self.assertEqual(sdoc["totals"]["wins"], 1)
            self.assertEqual(sdoc["totals"]["losses"], 1)
            self.assertEqual(len(sdoc["matches"]), 2)
            self.assertIn("core", sdoc["by_cohort"])
            self.assertIn("unseen", sdoc["by_cohort"])
            self.assertNotIn("cheese_radar", sdoc["by_cohort"])

            for idx, m in enumerate(sdoc["matches"], start=1):
                self.assertEqual(m["index"], idx)
                self.assertTrue(m["slug"].startswith(f"{idx:03d}_"))
                self.assertTrue(Path(m["replay_path"]).is_file())
                self.assertEqual(Path(m["replay_path"]).parent, out_dir / "replays")
                self.assertTrue(Path(m["our_log_path"]).is_file())
                self.assertEqual(Path(m["our_log_path"]).parent, out_dir / "logs")
                self.assertTrue(Path(m["opp_log_path"]).is_file())
            # Verify zero-copy hardlink inode match on same filesystem
            self.assertEqual(
                Path(sdoc["matches"][0]["replay_path"]).stat().st_ino,
                rp1.stat().st_ino,
            )

    def test_tactics_streamed_catalog_tier_does_not_clobber_queue_tier(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            arena_dir, canary = _make_synthetic_arena(root, num_core=6, num_unseen=0)
            fake_repo = _make_fake_repo(root)
            state_dir = root / "continuous_eval"
            snaps_dir = root / "snapshots"
            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            enq = CE.enqueue_revision(
                conn=conn,
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                label="tier_collision_test",
                tiers_spec="tier1_core_dummy,tier2_all_dummy,tier3_core_self",
                canary_opponents=canary,
            )
            rev_id = enq["rev_id"]
            # Trim to 1 shard per tactics tier for crisp deterministic execution
            with conn:
                conn.execute("DELETE FROM tactics_queue WHERE shard_index > 0")
            conn.close()

            def mock_tactics_runner(
                item: dict[str, Any],
                _rev_meta: dict[str, Any],
                _sjsonl: Path,
                _ojson: Path,
                on_record: Any,
            ) -> list[dict[str, Any]]:
                qtier = item["tier"]
                if qtier == "tier1_core_dummy":
                    on_record({
                        "scenario_id": "sc_canon",
                        "tier": "canonical",
                        "category": "kiting-concave",
                        "terrain": "open",
                        "race": "Zerg",
                        "enemy_race": "Terran",
                        "passed": True,
                        "trade_ratio": 4.2,
                    })
                    on_record({
                        "scenario_id": "sc_econ",
                        "tier": "econ-harass",
                        "category": "runby-defense",
                        "terrain": "mineral-line-harass",
                        "race": "Protoss",
                        "enemy_race": "Zerg",
                        "passed": True,
                        "trade_ratio": 3.5,
                    })
                elif qtier == "tier2_all_dummy":
                    # Attempt to overwrite sc_canon with a fail -> MUST be blocked by preserve_tier1!
                    on_record({
                        "scenario_id": "sc_canon",
                        "tier": "canonical",
                        "category": "kiting-concave",
                        "terrain": "open",
                        "race": "Zerg",
                        "enemy_race": "Terran",
                        "passed": False,
                        "trade_ratio": 0.4,
                    })
                    on_record({
                        "scenario_id": "sc_extra",
                        "tier": "regression",
                        "category": "spellcasters",
                        "terrain": "open",
                        "race": "Terran",
                        "enemy_race": "Protoss",
                        "passed": True,
                        "trade_ratio": 2.8,
                    })
                elif qtier == "tier3_core_self":
                    on_record({
                        "scenario_id": "sc_self",
                        "tier": "canonical",
                        "category": "kiting-concave",
                        "terrain": "open",
                        "race": "Zerg",
                        "enemy_race": "Zerg",
                        "passed": True,
                        "trade_ratio": 1.9,
                    })
                return []

            daemon = CE.EvalDaemon(
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                ladder_workers=0,
                tactics_workers=1,
                max_total_sc2=4,
                poll_sec=0.05,
                once=True,
                tactics_runner=mock_tactics_runner,
                active_sc2_counter=lambda: 0,
            )
            daemon.run_forever(write_pid=False)
            daemon.close()

            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            try:
                rows = {
                    (r["opponent_mode"], r["scenario_id"]): dict(r)
                    for r in conn.execute(
                        "SELECT * FROM tactics_results WHERE rev_id = ?", (rev_id,)
                    ).fetchall()
                }
                self.assertEqual(rows[("dummy", "sc_canon")]["tier"], "tier1_core_dummy")
                self.assertEqual(rows[("dummy", "sc_canon")]["passed"], 1)
                self.assertAlmostEqual(rows[("dummy", "sc_canon")]["trade_ratio"], 4.2, places=2)
                self.assertEqual(rows[("dummy", "sc_econ")]["tier"], "tier1_core_dummy")
                self.assertEqual(rows[("dummy", "sc_extra")]["tier"], "tier2_all_dummy")
                self.assertEqual(rows[("self", "sc_self")]["tier"], "tier3_core_self")

                # Verify direct upsert_tactics_result explicit tier param & queue_tier fallback
                with conn:
                    CE.upsert_tactics_result(
                        conn,
                        {
                            "rev_id": rev_id,
                            "opponent_mode": "dummy",
                            "scenario_id": "sc_direct",
                            "tier": "econ-harass",
                            "category": "runby-offense",
                            "terrain": "open",
                            "race": "Zerg",
                            "enemy_race": "Terran",
                            "passed": 1,
                            "trade_ratio": 2.0,
                            "win_margin": 100.0,
                            "our_surviving_val": 200.0,
                            "enemy_surviving_val": 0.0,
                            "elapsed_frames": 150,
                            "step_p95_ms": 12.0,
                            "finished_at": CE.utc_now_iso(),
                        },
                        tier="tier1_core_dummy",
                    )
                    CE.upsert_tactics_result(
                        conn,
                        {
                            "rev_id": rev_id,
                            "opponent_mode": "dummy",
                            "scenario_id": "sc_qfallback",
                            "queue_tier": "tier2_all_dummy",
                            "tier": "canonical",
                            "category": "kiting-concave",
                            "terrain": "open",
                            "race": "Zerg",
                            "enemy_race": "Terran",
                            "passed": 1,
                            "trade_ratio": 2.0,
                            "win_margin": 100.0,
                            "our_surviving_val": 200.0,
                            "enemy_surviving_val": 0.0,
                            "elapsed_frames": 150,
                            "step_p95_ms": 12.0,
                            "finished_at": CE.utc_now_iso(),
                        },
                    )
                d_tier = conn.execute(
                    "SELECT tier FROM tactics_results WHERE rev_id=? AND scenario_id='sc_direct'",
                    (rev_id,),
                ).fetchone()["tier"]
                q_tier = conn.execute(
                    "SELECT tier FROM tactics_results WHERE rev_id=? AND scenario_id='sc_qfallback'",
                    (rev_id,),
                ).fetchone()["tier"]
                self.assertEqual(d_tier, "tier1_core_dummy")
                self.assertEqual(q_tier, "tier2_all_dummy")

                # Refresh and verify latest_milestones.json attribution
                CE.write_live_state_files(conn, state_dir)
                ms = json.loads((state_dir / "latest_milestones.json").read_text(encoding="utf-8"))["milestones"]
                # tier1_core_dummy: sc_canon, sc_econ, sc_direct = 3
                self.assertTrue(ms["tier1_core_dummy"]["completed"])
                self.assertEqual(ms["tier1_core_dummy"]["results_n"], 3)
                self.assertEqual(ms["tier1_core_dummy"]["passed"], 3)
                # tier2_all_dummy: full union of all dummy drills = 5
                self.assertTrue(ms["tier2_all_dummy"]["completed"])
                self.assertEqual(ms["tier2_all_dummy"]["results_n"], 5)
                self.assertEqual(ms["tier2_all_dummy"]["passed"], 5)
                # tier3_core_self: opponent_mode == 'self' = 1
                self.assertTrue(ms["tier3_core_self"]["completed"])
                self.assertEqual(ms["tier3_core_self"]["results_n"], 1)
                self.assertEqual(ms["tier3_core_self"]["passed"], 1)
            finally:
                conn.close()

    def test_milestones_all84_honesty_under_infra_error_and_failed(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            state_dir = root / "continuous_eval"
            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            try:
                now = CE.utc_now_iso()
                rev_id = "l90a_degraded_test"
                with conn:
                    conn.execute(
                        "INSERT INTO revisions (rev_id, label, status, created_at) "
                        "VALUES (?, 'l90a', 'completed', ?)",
                        (rev_id, now),
                    )
                    # tier1_sentinel: 2/2 done, 0 infra_error -> completed
                    for i in range(2):
                        conn.execute(
                            "INSERT INTO ladder_queue (rev_id, tier, priority, bot, opponent, map_name, random_seed, cohort, status, finished_at) "
                            "VALUES (?, 'tier1_sentinel', 10, 'Mothman-Z', ?, 'SynthMap_01', ?, 'core', 'done', ?)",
                            (rev_id, f"SynthBot_{i+1:02d}", i + 1, now),
                        )
                    # tier2_full84: 1 done + 1 infra_error -> degraded, NOT completed, all_84_ready MUST be False!
                    conn.execute(
                        "INSERT INTO ladder_queue (rev_id, tier, priority, bot, opponent, map_name, random_seed, cohort, status, finished_at) "
                        "VALUES (?, 'tier2_full84', 20, 'Mothman-T', 'SynthBot_03', 'SynthMap_02', 3, 'unseen', 'done', ?)",
                        (rev_id, now),
                    )
                    conn.execute(
                        "INSERT INTO ladder_queue (rev_id, tier, priority, bot, opponent, map_name, random_seed, cohort, status, finished_at) "
                        "VALUES (?, 'tier2_full84', 20, 'Mothman-P', 'SynthBot_04', 'SynthMap_02', 4, 'unseen', 'infra_error', ?)",
                        (rev_id, now),
                    )
                    t2_bad_id = int(conn.execute("SELECT last_insert_rowid()").fetchone()[0])
                    # tier3_multiseed: 0 done + 1 infra_error -> failed, NOT completed
                    conn.execute(
                        "INSERT INTO ladder_queue (rev_id, tier, priority, bot, opponent, map_name, random_seed, cohort, status, finished_at) "
                        "VALUES (?, 'tier3_multiseed', 30, 'Mothman-ZC', 'SynthBot_01', 'SynthMap_01', 5, 'cheese_radar', 'infra_error', ?)",
                        (rev_id, now),
                    )

                ms_deg = CE.build_milestones_payload(conn, state_dir, rev_id=rev_id)
                self.assertTrue(ms_deg["milestones"]["tier1_sentinel"]["completed"])
                self.assertEqual(ms_deg["milestones"]["tier1_sentinel"]["status"], "completed")
                self.assertFalse(ms_deg["milestones"]["tier2_full84"]["completed"])
                self.assertEqual(ms_deg["milestones"]["tier2_full84"]["status"], "degraded")
                self.assertIsNone(ms_deg["milestones"]["tier2_full84"]["completed_at"])
                self.assertEqual(ms_deg["milestones"]["tier2_full84"]["infra_error"], 1)
                self.assertFalse(ms_deg["milestones"]["tier3_multiseed"]["completed"])
                self.assertEqual(ms_deg["milestones"]["tier3_multiseed"]["status"], "failed")
                self.assertFalse(ms_deg["all_84_ready"])
                self.assertNotIn("tier2_full84", ms_deg["completed_milestones"])

                # Same honesty when status is 'failed'
                with conn:
                    conn.execute("UPDATE ladder_queue SET status = 'failed' WHERE id = ?", (t2_bad_id,))
                ms_fail = CE.build_milestones_payload(conn, state_dir, rev_id=rev_id)
                self.assertFalse(ms_fail["milestones"]["tier2_full84"]["completed"])
                self.assertEqual(ms_fail["milestones"]["tier2_full84"]["status"], "degraded")
                self.assertFalse(ms_fail["all_84_ready"])

                # Once all tier2_full84 items are cleanly 'done' (done == total, infra_error == 0, failed == 0) -> all_84_ready=True!
                with conn:
                    conn.execute("UPDATE ladder_queue SET status = 'done' WHERE id = ?", (t2_bad_id,))
                ms_ok = CE.build_milestones_payload(conn, state_dir, rev_id=rev_id)
                self.assertTrue(ms_ok["milestones"]["tier2_full84"]["completed"])
                self.assertEqual(ms_ok["milestones"]["tier2_full84"]["status"], "completed")
                self.assertTrue(ms_ok["all_84_ready"])
                self.assertIn("tier2_full84", ms_ok["completed_milestones"])
            finally:
                conn.close()

    def test_tmp_disk_space_guard_defers_spawns_and_resumes_when_freed(self) -> None:
        self.assertAlmostEqual(CE.DEFAULT_MIN_TMP_FREE_GB, 2.0, places=2)
        self.assertEqual(CE.DEFAULT_INFRA_CIRCUIT_BREAKER_THRESHOLD, 4)
        self.assertAlmostEqual(CE.DEFAULT_INFRA_CIRCUIT_BREAKER_BACKOFF_SEC, 45.0, places=1)
        args = CE.build_arg_parser().parse_args(["run"])
        self.assertAlmostEqual(args.min_tmp_free_gb, 2.0, places=2)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            arena_dir, canary = _make_synthetic_arena(root, num_core=6, num_unseen=0)
            fake_repo = _make_fake_repo(root)
            state_dir = root / "continuous_eval"
            snaps_dir = root / "snapshots"
            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            enq = CE.enqueue_revision(
                conn=conn,
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                label="tmp_guard_test",
                tiers_spec="tier1_sentinel,tier1_core_dummy",
                canary_opponents=canary,
            )
            rev_id = enq["rev_id"]
            first_lq = int(
                conn.execute("SELECT id FROM ladder_queue WHERE rev_id = ? ORDER BY id ASC LIMIT 1", (rev_id,)).fetchone()["id"]
            )
            with conn:
                conn.execute("DELETE FROM ladder_queue WHERE rev_id = ? AND id != ?", (rev_id, first_lq))
                conn.execute("DELETE FROM tactics_queue WHERE rev_id = ? AND shard_index > 0", (rev_id,))
            conn.close()

            tmp_free = [0.4]  # Below 2.0 GB floor
            ran_events: list[str] = []

            def mock_ladder(item: dict[str, Any], _rm: dict[str, Any], _wa: Path) -> dict[str, Any]:
                ran_events.append("ladder")
                return {
                    "rev_id": item["rev_id"],
                    "queue_id": item["id"],
                    "tier": item["tier"],
                    "bot": item["bot"],
                    "our_race": CE.normalize_race_full("", item["bot"]),
                    "opponent": item["p2_alias"] or item["opponent"],
                    "opp_cohort": item["cohort"],
                    "map_name": item["map_name"],
                    "random_seed": item["random_seed"],
                    "result": "win",
                    "state_result": "win",
                    "game_score": 88.0,
                    "trade_ratio": 1.8,
                    "duration_sec": 380.0,
                    "step_avg_ms": 12.0,
                    "step_p95_ms": 20.0,
                    "finished_at": CE.utc_now_iso(),
                }

            def mock_tactics(item: dict[str, Any], _rm: dict[str, Any], _s: Path, _o: Path, on_rec: Any) -> list[dict[str, Any]]:
                ran_events.append("tactics")
                on_rec({
                    "scenario_id": "sc_tmp_01",
                    "category": "kiting-concave",
                    "terrain": "open",
                    "race": "Zerg",
                    "enemy_race": "Terran",
                    "passed": True,
                    "trade_ratio": 2.4,
                })
                return []

            daemon = CE.EvalDaemon(
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                ladder_workers=1,
                tactics_workers=1,
                max_total_sc2=4,
                poll_sec=0.05,
                min_tmp_free_gb=2.0,
                once=True,
                ladder_runner=mock_ladder,
                tactics_runner=mock_tactics,
                active_sc2_counter=lambda: 0,
                tmp_free_gb_getter=lambda: tmp_free[0],
            )
            t = threading.Thread(target=daemon.run_forever, kwargs={"write_pid": False}, daemon=True)
            t.start()

            # While /tmp free < 2.0 GB, neither ladder nor tactics may launch (zero burned items!)
            time.sleep(0.18)
            self.assertEqual(ran_events, [])

            # Free up /tmp >= 2.0 GB -> both launch immediately and drain cleanly!
            tmp_free[0] = 12.5
            t.join(timeout=5.0)
            self.assertFalse(t.is_alive())
            self.assertEqual(sorted(ran_events), ["ladder", "tactics"])

    def test_container_error_circuit_breaker_backoff_and_tmp_recheck(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            arena_dir, canary = _make_synthetic_arena(root, num_core=6, num_unseen=0)
            fake_repo = _make_fake_repo(root)
            state_dir = root / "continuous_eval"
            snaps_dir = root / "snapshots"
            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            enq = CE.enqueue_revision(
                conn=conn,
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                label="cb_test",
                tiers_spec="tier1_sentinel",
                canary_opponents=canary,
            )
            rev_id = enq["rev_id"]
            keep2 = [
                int(r["id"])
                for r in conn.execute(
                    "SELECT id FROM ladder_queue WHERE rev_id = ? AND cohort = 'core' ORDER BY id ASC LIMIT 2",
                    (rev_id,),
                ).fetchall()
            ]
            with conn:
                conn.execute(
                    f"DELETE FROM ladder_queue WHERE rev_id = ? AND id NOT IN ({','.join('?' for _ in keep2)})",
                    [rev_id, *keep2],
                )
            conn.close()

            call_times: list[float] = []
            tmp_free = [10.0]
            lock = threading.Lock()

            def cb_mock_runner(item: dict[str, Any], _rm: dict[str, Any], _wa: Path) -> dict[str, Any]:
                with lock:
                    call_times.append(time.monotonic())
                    n_call = len(call_times)
                base = {
                    "rev_id": item["rev_id"],
                    "queue_id": item["id"],
                    "tier": item["tier"],
                    "bot": item["bot"],
                    "our_race": CE.normalize_race_full("", item["bot"]),
                    "opponent": item["p2_alias"] or item["opponent"],
                    "opp_cohort": item["cohort"],
                    "map_name": item["map_name"],
                    "random_seed": item["random_seed"],
                    "finished_at": CE.utc_now_iso(),
                }
                # First 4 calls hit ContainerError (trips circuit-breaker on call #4);
                # also dip /tmp free space on call #4 to prove post-backoff /tmp re-check!
                if n_call <= 4:
                    if n_call == 4:
                        tmp_free[0] = 0.5
                    return {
                        **base,
                        "result": "loss",
                        "state_result": "loss",
                        "raw_result": "ContainerError",
                        "score_missing": True,
                        "game_score": 0.0,
                        "duration_sec": 0.0,
                        "crashes": 0,
                        "replay_path": "",
                    }
                return {
                    **base,
                    "result": "win",
                    "state_result": "win",
                    "raw_result": "Player1Win",
                    "score_missing": False,
                    "game_score": 90.0,
                    "trade_ratio": 2.0,
                    "duration_sec": 400.0,
                    "step_avg_ms": 11.0,
                    "step_p95_ms": 19.0,
                    "crashes": 0,
                    "replay_path": "/tmp/cb_ok.SC2Replay",
                }

            daemon = CE.EvalDaemon(
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                ladder_workers=1,
                tactics_workers=0,
                max_total_sc2=4,
                poll_sec=0.05,
                max_infra_retries=5,
                min_tmp_free_gb=2.0,
                infra_cb_threshold=4,
                infra_cb_backoff_sec=0.22,
                once=True,
                ladder_runner=cb_mock_runner,
                active_sc2_counter=lambda: 0,
                tmp_free_gb_getter=lambda: tmp_free[0],
            )
            t = threading.Thread(target=daemon.run_forever, kwargs={"write_pid": False}, daemon=True)
            t.start()

            # Wait until call #4 trips circuit breaker
            deadline = time.monotonic() + 3.0
            while len(call_times) < 4 and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertEqual(len(call_times), 4)
            self.assertEqual(daemon._circuit_breaker_trips, 1)

            # Even AFTER the 0.22s backoff expires, /tmp is still 0.5 GB -> must STILL NOT launch call #5!
            time.sleep(0.32)
            self.assertEqual(len(call_times), 4)

            # Recover /tmp free space -> resumes immediately and finishes both items cleanly!
            tmp_free[0] = 15.0
            t.join(timeout=5.0)
            self.assertFalse(t.is_alive())
            self.assertEqual(len(call_times), 6)  # 4 infra errors + 2 successful wins
            self.assertGreaterEqual(call_times[4] - call_times[3], 0.28)
            self.assertEqual(daemon._consecutive_infra_errors, 0)

            check_conn = CE.open_db(state_dir / "eval_stream.sqlite")
            try:
                statuses = [
                    r["status"]
                    for r in check_conn.execute(
                        "SELECT status FROM ladder_queue WHERE rev_id = ?", (rev_id,)
                    ).fetchall()
                ]
                self.assertEqual(statuses, ["done", "done"])
                res_cnt = check_conn.execute(
                    "SELECT COUNT(*) AS c FROM ladder_results WHERE rev_id = ?", (rev_id,)
                ).fetchone()["c"]
                self.assertEqual(res_cnt, 2)
            finally:
                check_conn.close()

    def test_mem_available_guard_defers_spawns_and_resumes_when_recovered(self) -> None:
        self.assertAlmostEqual(CE.DEFAULT_MIN_MEM_AVAILABLE_GB, 16.0, places=2)
        args = CE.build_arg_parser().parse_args(["run"])
        self.assertAlmostEqual(args.min_mem_available_gb, 16.0, places=2)
        args_custom = CE.build_arg_parser().parse_args(["start", "--min-mem-available-gb", "24.5"])
        self.assertAlmostEqual(args_custom.min_mem_available_gb, 24.5, places=2)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake_meminfo = root / "meminfo"
            fake_meminfo.write_text(
                "MemTotal:       131198836 kB\n"
                "MemFree:         2097152 kB\n"
                "MemAvailable:   16777216 kB\n",
                encoding="utf-8",
            )
            self.assertAlmostEqual(CE.get_mem_available_gb(str(fake_meminfo)), 16.0, places=4)

            arena_dir, canary = _make_synthetic_arena(root, num_core=6, num_unseen=0)
            fake_repo = _make_fake_repo(root)
            state_dir = root / "continuous_eval"
            snaps_dir = root / "snapshots"
            conn = CE.open_db(state_dir / "eval_stream.sqlite")
            enq = CE.enqueue_revision(
                conn=conn,
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                label="mem_guard_test",
                tiers_spec="tier1_sentinel,tier1_core_dummy",
                canary_opponents=canary,
            )
            rev_id = enq["rev_id"]
            first_lq = int(
                conn.execute("SELECT id FROM ladder_queue WHERE rev_id = ? ORDER BY id ASC LIMIT 1", (rev_id,)).fetchone()["id"]
            )
            with conn:
                conn.execute("DELETE FROM ladder_queue WHERE rev_id = ? AND id != ?", (rev_id, first_lq))
                conn.execute("DELETE FROM tactics_queue WHERE rev_id = ? AND shard_index > 0", (rev_id,))
            conn.close()

            mem_avail = [6.5]  # Below 16.0 GB floor
            ran_events: list[str] = []

            def mock_ladder(item: dict[str, Any], _rm: dict[str, Any], _wa: Path) -> dict[str, Any]:
                ran_events.append("ladder")
                return {
                    "rev_id": item["rev_id"],
                    "queue_id": item["id"],
                    "tier": item["tier"],
                    "bot": item["bot"],
                    "our_race": CE.normalize_race_full("", item["bot"]),
                    "opponent": item["p2_alias"] or item["opponent"],
                    "opp_cohort": item["cohort"],
                    "map_name": item["map_name"],
                    "random_seed": item["random_seed"],
                    "result": "win",
                    "state_result": "win",
                    "game_score": 88.0,
                    "trade_ratio": 1.8,
                    "duration_sec": 380.0,
                    "step_avg_ms": 12.0,
                    "step_p95_ms": 20.0,
                    "finished_at": CE.utc_now_iso(),
                }

            def mock_tactics(item: dict[str, Any], _rm: dict[str, Any], _s: Path, _o: Path, on_rec: Any) -> list[dict[str, Any]]:
                ran_events.append("tactics")
                on_rec({
                    "scenario_id": "sc_mem_01",
                    "category": "kiting-concave",
                    "terrain": "open",
                    "race": "Zerg",
                    "enemy_race": "Terran",
                    "passed": True,
                    "trade_ratio": 2.4,
                })
                return []

            daemon = CE.EvalDaemon(
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                ladder_workers=1,
                tactics_workers=1,
                max_total_sc2=4,
                poll_sec=0.05,
                min_tmp_free_gb=2.0,
                min_mem_available_gb=16.0,
                once=True,
                ladder_runner=mock_ladder,
                tactics_runner=mock_tactics,
                active_sc2_counter=lambda: 0,
                tmp_free_gb_getter=lambda: 50.0,
                mem_available_gb_getter=lambda: mem_avail[0],
            )
            t = threading.Thread(target=daemon.run_forever, kwargs={"write_pid": False}, daemon=True)
            t.start()

            # While host MemAvailable < 16.0 GB, neither ladder nor tactics may launch
            time.sleep(0.18)
            self.assertEqual(ran_events, [])

            # Recover MemAvailable >= 16.0 GB -> both launch immediately and drain cleanly
            mem_avail[0] = 32.0
            t.join(timeout=5.0)
            self.assertFalse(t.is_alive())
            self.assertEqual(sorted(ran_events), ["ladder", "tactics"])

            # Verify 0.0 disables the MemAvailable guard completely
            daemon_disabled = CE.EvalDaemon(
                repo_dir=fake_repo,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snaps_dir,
                min_mem_available_gb=0.0,
                active_sc2_counter=lambda: 0,
                tmp_free_gb_getter=lambda: 50.0,
                mem_available_gb_getter=lambda: 0.5,
            )
            try:
                self.assertTrue(daemon_disabled._check_mem_available_ok())
            finally:
                daemon_disabled.close()


if __name__ == "__main__":
    unittest.main()
