#!/usr/bin/env python3
"""Unit tests for Phase-2 Fast-Iteration Tooling Lane B (`fast-sprt`).

Covers:
  1. Pillar 5A: `acquire_active_bench_lock` / `release_active_bench_lock` / `is_active_bench_locked`
     (live PID vs dead stale PID `pid=99999999` auto-recovery + `EvalDaemon` auto-yield & resume).
  2. Pillar 5B: `MatchedPairEarlyStopper` (`min_matches=10` holdoff, paired `dW <= -3`,
     `GS_UCB < -1.5`, noisy `0.0`-mean high-SE non-trigger, winning non-trigger, standalone
     `losses - wins >= 6`, baseline loaders, and `execute_arena_matches` `stop_event` skipping).
  3. Pillar 2B: `tools/extract-incident-fixture.py` (`.json` and Racket `.sexp` fixture generation).
  4. Pillar 5C: `tools/fast-loop-driver.py` (`--dry-run` plans and fail-fast stage propagation).

Pure Python 3 stdlib unittest (< 3s, zero live SC2 containers or podman invocations).
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from typing import Any


REPO_ROOT = Path(__file__).resolve().parent.parent
ARENA_PATH = REPO_ROOT / "tools" / "run-local-sc2-arena.py"
DAEMON_PATH = REPO_ROOT / "tools" / "continuous-eval-daemon.py"
EXTRACT_PATH = REPO_ROOT / "tools" / "extract-incident-fixture.py"
DRIVER_PATH = REPO_ROOT / "tools" / "fast-loop-driver.py"


def _load_module(name: str, path: Path) -> Any:
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


ARENA = _load_module("fast_sprt_arena_mod", ARENA_PATH)
DAEMON = _load_module("fast_sprt_daemon_mod", DAEMON_PATH)
EXTRACT = _load_module("fast_sprt_extract_mod", EXTRACT_PATH)
DRIVER = _load_module("fast_sprt_driver_mod", DRIVER_PATH)


def _make_executable(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _make_synthetic_driver_repo(
    root: Path,
    fail_target: str = "",
) -> tuple[Path, Path]:
    """Create a hermetic synthetic repo with lightweight stub scripts logging calls."""
    repo = root / "synth_repo"
    tools = repo / "tools"
    lib_dir = repo / "lib"
    tests_dir = repo / "tests"
    for d in (tools, lib_dir, tests_dir):
        d.mkdir(parents=True, exist_ok=True)

    (lib_dir / "bot-runtime.rkt").write_text("#lang racket/base\n", encoding="utf-8")
    (tests_dir / "run-all-tests.rkt").write_text("#lang racket/base\n", encoding="utf-8")
    inv_log = root / "invocations.jsonl"

    def _py_stub(name: str, sleep_s: float = 0.0) -> str:
        rc = 1 if fail_target == name else 0
        return (
            "#!/usr/bin/env python3\n"
            "import json, sys, time\n"
            f"if {sleep_s} > 0:\n"
            f"    time.sleep({sleep_s})\n"
            f"with open({str(inv_log)!r}, 'a', encoding='utf-8') as fh:\n"
            f"    fh.write(json.dumps({{'target': {name!r}, 'argv': sys.argv[1:], 'ts': time.time()}}) + '\\n')\n"
            f"sys.exit({rc})\n"
        )

    _make_executable(tools / "audit-generality-layering.py", _py_stub("stage0"))
    _make_executable(tools / "run-local-sc2-arena.py", _py_stub("stage2"))

    # Stub bash wrapper for tools/racket-lane-test.sh supporting --warm-base and --base-zo-dir
    lane_rc = 1 if fail_target == "stage1" else 0
    _make_executable(
        tools / "racket-lane-test.sh",
        "#!/usr/bin/env bash\n"
        "# stub supporting --warm-base and --base-zo-dir\n"
        "set -euo pipefail\n"
        f"python3 -c \"import json, sys, time; open({str(inv_log)!r}, 'a').write(json.dumps({{'target': 'stage1_lane', 'argv': sys.argv[1:], 'ts': time.time()}}) + '\\n')\" \"$@\"\n"
        "if [[ \"$*\" == *\"--warm-base\"* ]]; then\n"
        "  exit 0\n"
        "fi\n"
        f"exit {lane_rc}\n",
    )

    # Fake racket binary dispatching Stage 1.5 scripts cleanly in <50ms
    fake_racket = root / "bin" / "fake-racket"
    _make_executable(
        fake_racket,
        "#!/usr/bin/env python3\n"
        "import json, os, pathlib, sys, time\n"
        "script = pathlib.Path(sys.argv[1]).name if len(sys.argv) > 1 else 'unknown'\n"
        "if '--write-baseline' in sys.argv:\n"
        "    idx = sys.argv.index('--write-baseline')\n"
        "    bp = pathlib.Path(sys.argv[idx + 1])\n"
        "    bp.parent.mkdir(parents=True, exist_ok=True)\n"
        "    bp.write_text('((baseline . #t))\\n', encoding='utf-8')\n"
        "    sys.exit(0)\n"
        "time.sleep(0.06)\n"
        f"with open({str(inv_log)!r}, 'a', encoding='utf-8') as fh:\n"
        "    fh.write(json.dumps({'target': script, 'argv': sys.argv[1:], 'ts': time.time()}) + '\\n')\n"
        f"fail_target = {fail_target!r}\n"
        "sys.exit(1 if fail_target == script else 0)\n",
    )
    for rkt_name in (
        "headless-macro-sim.rkt",
        "closed-loop-stability-audit.rkt",
        "behavioral-diff-gate.rkt",
    ):
        (tools / rkt_name).write_text("#lang racket/base\n", encoding="utf-8")

    return repo, fake_racket


class TestActiveBenchLockAndDaemonYield(unittest.TestCase):
    def test_01_active_bench_lock_live_pid_acquire_and_release(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            lock_path = Path(td) / "continuous_eval" / "active_bench.lock"
            self.assertFalse(ARENA.is_active_bench_locked(lock_path))
            self.assertFalse(DAEMON.is_active_bench_locked(lock_path))

            meta = ARENA.acquire_active_bench_lock(lock_path, tag="iter92_canary")
            self.assertEqual(meta["pid"], os.getpid())
            self.assertEqual(meta["tag"], "iter92_canary")
            self.assertTrue(bool(meta["started_at"]))
            self.assertTrue(lock_path.is_file())

            self.assertTrue(ARENA.is_active_bench_locked(lock_path))
            self.assertTrue(DAEMON.is_active_bench_locked(lock_path))

            released = ARENA.release_active_bench_lock(lock_path)
            self.assertTrue(released)
            self.assertFalse(lock_path.exists())
            self.assertFalse(ARENA.is_active_bench_locked(lock_path))

    def test_02_active_bench_lock_dead_stale_pid_auto_recovery(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            lock_path = Path(td) / "continuous_eval" / "active_bench.lock"
            ARENA.acquire_active_bench_lock(
                lock_path,
                tag="crashed_bench_88e",
                pid=99999999,
            )
            self.assertTrue(lock_path.is_file())
            # Must detect dead PID via os.kill(99999999, 0), return False, and delete stale file
            self.assertFalse(ARENA.is_active_bench_locked(lock_path))
            self.assertFalse(lock_path.exists())

            # Verify identical dead-PID cleanup in continuous-eval-daemon helper
            DAEMON.acquire_active_bench_lock(
                lock_path,
                tag="crashed_bench_88e_daemon",
                pid=99999999,
            )
            self.assertTrue(lock_path.is_file())
            self.assertFalse(DAEMON.is_active_bench_locked(lock_path))
            self.assertFalse(lock_path.exists())

    def test_03_active_bench_lock_corrupt_json_auto_recovery(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            lock_path = Path(td) / "continuous_eval" / "active_bench.lock"
            lock_path.parent.mkdir(parents=True, exist_ok=True)
            lock_path.write_text("{corrupt-json", encoding="utf-8")
            self.assertFalse(DAEMON.is_active_bench_locked(lock_path))
            self.assertFalse(lock_path.exists())

    def test_04_daemon_yields_when_active_bench_locked_and_resumes_on_release(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            arena_dir = root / "arena"
            (arena_dir / "bots").mkdir(parents=True)
            (arena_dir / "maps").mkdir(parents=True)
            state_dir = arena_dir / "continuous_eval"
            snapshots_dir = arena_dir / "snapshots"
            repo_dir = root / "repo"
            repo_dir.mkdir(parents=True)

            lock_path = state_dir / "active_bench.lock"
            ARENA.acquire_active_bench_lock(lock_path, tag="interactive_canary_18")

            executed_items: list[int] = []

            def _fake_ladder_runner(
                item: dict[str, Any],
                _rev_meta: dict[str, Any],
                _work_arena: Path,
            ) -> dict[str, Any]:
                # Assert lock was already released before ladder_runner executed
                self.assertFalse(lock_path.exists())
                executed_items.append(int(item["id"]))
                return {
                    "rev_id": item["rev_id"],
                    "queue_id": item["id"],
                    "tier": item["tier"],
                    "bot": item["bot"],
                    "our_race": "Protoss",
                    "opponent": item["opponent"],
                    "opp_cohort": "core",
                    "map_name": item["map_name"],
                    "random_seed": 42,
                    "result": "win",
                    "state_result": "win",
                    "raw_result": "Player1Win",
                    "game_score": 68.0,
                    "trade_ratio": 1.4,
                    "duration_sec": 300.0,
                    "step_avg_ms": 6.0,
                    "step_p95_ms": 9.0,
                    "crashes": 0,
                    "wire_rejects": 0,
                    "self_cancel": 0,
                    "arbiter_error": 0,
                    "own_retreat_ticks": 0,
                    "grm_flag": 0,
                    "apm_p0_drops": 0,
                    "apm_p1_drops": 0,
                    "supply_block_pct": 2.0,
                    "w6_workers": 52,
                    "replay_path": "",
                    "log_path": "",
                    "host_loadavg": 1.0,
                    "finished_at": DAEMON.utc_now_iso(),
                    "infra_error": False,
                }

            daemon = DAEMON.EvalDaemon(
                repo_dir=repo_dir,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=snapshots_dir,
                ladder_workers=1,
                tactics_workers=0,
                poll_sec=0.05,
                min_tmp_free_gb=0.0,
                min_mem_available_gb=0.0,
                once=True,
                ladder_runner=_fake_ladder_runner,
                active_sc2_counter=lambda: 0,
            )
            with daemon.conn:
                daemon.conn.execute(
                    "INSERT INTO revisions (rev_id, label, snapshot_dir, status, created_at) VALUES (?, ?, ?, 'active', ?)",
                    ("rev_test_1", "rev_test_1", str(repo_dir), DAEMON.utc_now_iso()),
                )
                daemon.conn.execute(
                    """
                    INSERT INTO ladder_queue
                        (rev_id, tier, priority, bot, opponent, map_name, random_seed, cohort, status)
                    VALUES ('rev_test_1', 'tier1_sentinel', 10, 'Mothman-P', 'oberon', 'PersephoneAIE_v4', 1, 'core', 'queued')
                    """
                )

            def _delayed_unlock() -> None:
                time.sleep(0.16)
                ARENA.release_active_bench_lock(lock_path)

            stderr_buf = io.StringIO()
            unlocker = threading.Thread(target=_delayed_unlock, daemon=True)
            unlocker.start()
            with contextlib.redirect_stderr(stderr_buf):
                rc = daemon.run_forever(write_pid=False)
            unlocker.join(timeout=1.0)

            self.assertEqual(rc, 0)
            self.assertEqual(len(executed_items), 1)
            err_out = stderr_buf.getvalue()
            self.assertIn("[daemon] Yielding to active interactive bench", err_out)
            self.assertIn("tag=interactive_canary_18", err_out)

    def test_05_daemon_ignores_dead_pid_bench_lock_and_throttles_log(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            arena_dir = root / "arena"
            state_dir = arena_dir / "continuous_eval"
            daemon = DAEMON.EvalDaemon(
                repo_dir=root,
                arena_dir=arena_dir,
                state_dir=state_dir,
                snapshots_dir=arena_dir / "snapshots",
                ladder_workers=0,
                tactics_workers=0,
                min_tmp_free_gb=0.0,
                min_mem_available_gb=0.0,
                active_sc2_counter=lambda: 0,
                bench_lock_warn_throttle_sec=60.0,
            )
            try:
                lock_path = state_dir / "active_bench.lock"
                # Stale dead PID does not block launch
                DAEMON.acquire_active_bench_lock(lock_path, tag="stale", pid=99999999)
                self.assertTrue(daemon._can_launch_container())
                self.assertFalse(lock_path.exists())

                # Live PID blocks launch and throttles warning across repeated polls
                DAEMON.acquire_active_bench_lock(lock_path, tag="live_run")
                stderr_buf = io.StringIO()
                with contextlib.redirect_stderr(stderr_buf):
                    self.assertFalse(daemon._can_launch_container())
                    self.assertFalse(daemon._can_launch_container())
                    self.assertFalse(daemon._can_launch_container())
                lines = [ln for ln in stderr_buf.getvalue().splitlines() if "Yielding to active interactive bench" in ln]
                self.assertEqual(len(lines), 1)
            finally:
                daemon.close()


class TestMatchedPairEarlyStopper(unittest.TestCase):
    def test_06_sprt_holds_off_before_min_matches_10(self) -> None:
        baseline = {
            ("Mothman-P", f"Bot_{i}", "MapA"): {"outcome": "W", "game_state_score": 70.0}
            for i in range(12)
        }
        stopper = ARENA.MatchedPairEarlyStopper(baseline=baseline, min_matches=10)
        for i in range(9):
            st = stopper.observe("Mothman-P", f"Bot_{i}", "MapA", outcome="L", game_state_score=20.0)
            self.assertFalse(st["triggered"], f"Should not trigger at match #{i+1} (< 10)")
            self.assertEqual(st["completed_matches"], i + 1)

        st10 = stopper.observe("Mothman-P", "Bot_9", "MapA", outcome="L", game_state_score=20.0)
        self.assertTrue(st10["triggered"])
        self.assertEqual(st10["verdict"], "HOLD-ZIP")
        self.assertEqual(st10["completed_matches"], 10)
        self.assertEqual(st10["paired_net_wins"], -10.0)

    def test_07_sprt_triggers_at_n10_on_paired_dw_le_neg3(self) -> None:
        # Isolate dW rule by keeping game_state_score identical (50.0 vs 50.0 -> GS_UCB = 0.0)
        baseline = {
            ("Mothman-Z", f"Opp_{i}", "MapA"): {
                "outcome": "W" if i < 7 else "L",
                "game_state_score": 50.0,
            }
            for i in range(10)
        }
        # Case A: dW = -2 (5W-5L vs 7W-3L) -> must NOT trigger
        stopper_ok = ARENA.MatchedPairEarlyStopper(baseline=baseline, min_matches=10, max_net_loss=3)
        for i in range(10):
            cand_out = "W" if i < 5 else "L"
            st = stopper_ok.observe("Mothman-Z", f"Opp_{i}", "MapA", outcome=cand_out, game_state_score=50.0)
        self.assertFalse(st["triggered"])
        self.assertEqual(st["paired_net_wins"], -2.0)

        # Case B: dW = -3 (4W-6L vs 7W-3L) -> MUST trigger immediately at n=10
        stopper_bad = ARENA.MatchedPairEarlyStopper(baseline=baseline, min_matches=10, max_net_loss=3)
        for i in range(10):
            cand_out = "W" if i < 4 else "L"
            st = stopper_bad.observe("Mothman-Z", f"Opp_{i}", "MapA", outcome=cand_out, game_state_score=50.0)
        self.assertTrue(st["triggered"])
        self.assertEqual(st["paired_net_wins"], -3.0)
        self.assertIn("paired_net_wins", st["reason"])

    def test_08_sprt_triggers_at_n10_on_gs_ucb_below_neg1_5(self) -> None:
        # Isolate GS_UCB rule: identical 5W-5L outcomes (paired_net_wins == 0.0), consistent -3.0 GS drop
        baseline = {
            ("Mothman-T", f"Opp_{i}", "MapB"): {
                "outcome": "W" if i < 5 else "L",
                "game_state_score": 55.0,
            }
            for i in range(10)
        }
        deltas = [-3.0, -2.8, -3.2, -2.9, -3.1, -3.0, -2.7, -3.3, -3.0, -3.0]
        stopper = ARENA.MatchedPairEarlyStopper(
            baseline=baseline,
            min_matches=10,
            max_net_loss=3,
            gs_ucb_threshold=-1.5,
        )
        for i, d in enumerate(deltas):
            cand_out = "W" if i < 5 else "L"
            st = stopper.observe("Mothman-T", f"Opp_{i}", "MapB", outcome=cand_out, game_state_score=55.0 + d)
        self.assertTrue(st["triggered"])
        self.assertEqual(st["paired_net_wins"], 0.0)
        self.assertLess(st["gs_ucb"], -1.5)
        self.assertIn("gs_ucb=", st["reason"])

    def test_09_sprt_does_not_false_trigger_on_noisy_zero_mean_high_se(self) -> None:
        baseline = {
            ("Mothman-P", f"Opp_{i}", "MapC"): {"outcome": "W" if i % 2 == 0 else "L", "game_state_score": 50.0}
            for i in range(12)
        }
        stopper = ARENA.MatchedPairEarlyStopper(baseline=baseline, min_matches=10, gs_ucb_threshold=-1.5)
        for i in range(12):
            cand_out = "W" if i % 2 == 0 else "L"
            noisy_gs = 50.0 + (24.0 if i % 2 == 0 else -24.0)
            st = stopper.observe("Mothman-P", f"Opp_{i}", "MapC", outcome=cand_out, game_state_score=noisy_gs)
            self.assertFalse(st["triggered"])
        self.assertAlmostEqual(st["mean_delta_gs"], 0.0, places=3)
        self.assertGreater(st["gs_ucb"], 10.0)

    def test_10_sprt_does_not_false_trigger_on_winning_run(self) -> None:
        baseline = {
            ("Mothman-Z", f"Opp_{i}", "MapD"): {"outcome": "L", "game_state_score": 35.0}
            for i in range(12)
        }
        stopper = ARENA.MatchedPairEarlyStopper(baseline=baseline, min_matches=10)
        for i in range(12):
            st = stopper.observe("Mothman-Z", f"Opp_{i}", "MapD", outcome="W", game_state_score=65.0)
            self.assertFalse(st["triggered"])
        self.assertEqual(st["verdict"], "CONTINUE")
        self.assertEqual(st["paired_net_wins"], 12.0)
        self.assertGreater(st["gs_ucb"], 25.0)

    def test_11_sprt_standalone_no_baseline_losses_minus_wins_ge_6(self) -> None:
        # 3W-7L (losses - wins = 4 < 6) -> does NOT trigger
        s_ok = ARENA.MatchedPairEarlyStopper(baseline=None, min_matches=10, max_net_loss=3)
        for i in range(10):
            st = s_ok.observe("Mothman-P", f"Opp_{i}", "MapA", outcome="W" if i < 3 else "L")
        self.assertFalse(st["triggered"])

        # 2W-8L (losses - wins = 6 >= 6) -> triggers HOLD-ZIP
        s_bad = ARENA.MatchedPairEarlyStopper(baseline=None, min_matches=10, max_net_loss=3)
        for i in range(10):
            st = s_bad.observe("Mothman-P", f"Opp_{i}", "MapA", outcome="W" if i < 2 else "L")
        self.assertTrue(st["triggered"])
        self.assertIn("standalone losses-wins=6 >= 6", st["reason"])

    def test_12_sprt_baseline_loader_supports_run_dir_summary_score_and_unit_scale_gs(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            run_dir = Path(td) / "prev_run"
            run_dir.mkdir(parents=True)
            summary_matches = [
                {"bot1": "Mothman-P", "bot2": f"Bot_{i}", "map": "PersephoneAIE_v4", "outcome": "Win"}
                for i in range(10)
            ]
            score_matches = [
                {
                    "our_bot": "Mothman-P",
                    "opp_bot": f"Bot_{i}",
                    "map_canon": "PersephoneAIE_v4",
                    "result": "win",
                    "game_state_score": 0.60,
                }
                for i in range(10)
            ]
            (run_dir / "summary.json").write_text(json.dumps({"matches": summary_matches}), encoding="utf-8")
            (run_dir / "score.json").write_text(json.dumps({"matches": score_matches}), encoding="utf-8")

            stopper = ARENA.MatchedPairEarlyStopper(baseline=run_dir, min_matches=10)
            for i in range(10):
                # Keep Win outcomes so only unit-scale [0, 1] -> [0, 100] GS delta (-4.0) triggers
                st = stopper.observe("Mothman-P", f"Bot_{i}", "PersephoneAIE_v4", outcome="Win", game_state_score=0.56)
            self.assertTrue(st["triggered"])
            self.assertAlmostEqual(st["mean_delta_gs"], -4.0, places=2)
            self.assertLess(st["gs_ucb"], -1.5)

    def test_13_execute_arena_matches_sets_stop_event_and_skips_queued_tasks(self) -> None:
        b1 = ARENA.BotSpec(name="Mothman-P", race="P", bot_type="cpplinux", is_mothman=True)
        tasks = [
            ARENA.MatchTask(
                index=i + 1,
                bot1=b1,
                bot2=ARENA.BotSpec(name=f"Opp_{i}", race="Z", bot_type="python"),
                map_name="MapX",
                slug=f"{i+1:03d}_m",
            )
            for i in range(20)
        ]
        baseline = {("Mothman-P", f"Opp_{i}", "MapX"): {"outcome": "W", "game_state_score": 65.0} for i in range(20)}
        stopper = ARENA.MatchedPairEarlyStopper(baseline=baseline, min_matches=10, max_net_loss=3)
        stop_ev = threading.Event()
        launched_indices: list[int] = []
        lk = threading.Lock()

        def _fake_runner(
            task: Any,
            _total: int,
            _delay: float,
            ev: threading.Event,
        ) -> dict[str, Any]:
            if ev.is_set():
                return {
                    "index": task.index,
                    "bot1": task.bot1.name,
                    "bot2": task.bot2.name,
                    "map": task.map_name,
                    "outcome": "Skipped",
                    "raw_result": "SkippedEarlyStop",
                    "skipped_early_stop": True,
                }
            with lk:
                launched_indices.append(task.index)
            time.sleep(0.01)
            return {
                "index": task.index,
                "bot1": task.bot1.name,
                "bot2": task.bot2.name,
                "map": task.map_name,
                "outcome": "Loss",
                "raw_result": "Player2Win",
                "game_state_score": 30.0,
            }

        stdout_buf = io.StringIO()
        with contextlib.redirect_stdout(stdout_buf):
            results, sprt_info = ARENA.execute_arena_matches(
                tasks=tasks,
                concurrency=2,
                match_runner=_fake_runner,
                stopper=stopper,
                stop_event=stop_ev,
            )
        self.assertTrue(stop_ev.is_set())
        self.assertIsNotNone(sprt_info)
        assert sprt_info is not None
        self.assertTrue(sprt_info["triggered"])
        self.assertLess(len(results), 20)
        self.assertGreater(sprt_info["skipped_matches"], 0)
        self.assertEqual(len(results) + sprt_info["skipped_matches"], 20)
        self.assertIn("[SPRT EARLY-STOP] HOLD-ZIP", stdout_buf.getvalue())


class TestExtractIncidentFixture(unittest.TestCase):
    def _write_sample_jsonl(self, path: Path) -> None:
        rows = [
            {"frame": 1000, "posture": "defend", "minerals": 200, "gas": 50, "workers": 32},
            {
                "frame": 1344,
                "posture": "attack",
                "minerals": 310,
                "gas": 140,
                "workers": 42,
                "bases": 2,
                "ally_units": [
                    {"tag": 101, "type": "stalker", "x": 45.0, "y": 50.0, "hp": 80.0, "shields": 80.0},
                    {"tag": 102, "type": "immortal", "x": 43.5, "y": 49.0, "hp": 200.0, "shields": 100.0},
                ],
                "enemy_units": [
                    {"tag": 201, "type": "roach", "x": 58.0, "y": 62.0, "hp": 145.0, "shields": 0.0}
                ],
            },
            {
                "frame": 1456,
                "posture": "retreat-regroup",
                "minerals": 420,
                "gas": 180,
                "workers": 43,
                "bases": 2,
                "ally_units": {"stalker": 2},
                "enemy_units": {"roach": 3},
            },
            {"frame": 2200, "posture": "defend", "minerals": 600, "gas": 300, "workers": 50},
        ]
        path.write_text("\n".join(json.dumps(r) for r in rows) + "\n", encoding="utf-8")

    def test_14_extract_incident_fixture_jsonl_to_json(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            in_jsonl = Path(td) / "match.jsonl"
            out_json = Path(td) / "inc01.json"
            self._write_sample_jsonl(in_jsonl)

            proc = subprocess.run(
                [
                    sys.executable,
                    str(EXTRACT_PATH),
                    "--input",
                    str(in_jsonl),
                    "--from-sec",
                    "60",
                    "--to-sec",
                    "70",
                    "--id",
                    "iter92-posture-flip-01",
                    "--race",
                    "P",
                    "--expect-invariant",
                    "posture_flips_per_15s",
                    "--output",
                    str(out_json),
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(proc.returncode, 0)
            doc = json.loads(out_json.read_text(encoding="utf-8"))
            self.assertEqual(doc["incident-id"], "iter92-posture-flip-01")
            self.assertEqual(doc["race"], "P")
            self.assertEqual(doc["frame-start"], 1344)
            self.assertEqual(doc["frame-end"], 1568)
            self.assertEqual(doc["expected-invariant"], "posture_flips_per_15s")
            self.assertEqual([s["frame"] for s in doc["snapshots"]], [1344, 1456])
            self.assertEqual(len(doc["snapshots"][0]["ally-units"]), 2)
            self.assertEqual(len(doc["snapshots"][1]["enemy-units"]), 3)

    def test_15_extract_incident_fixture_jsonl_to_racket_sexp(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            in_jsonl = Path(td) / "match.jsonl"
            out_sexp = Path(td) / "inc01.sexp"
            self._write_sample_jsonl(in_jsonl)

            subprocess.run(
                [
                    sys.executable,
                    str(EXTRACT_PATH),
                    "--input",
                    str(in_jsonl),
                    "--from-sec",
                    "60",
                    "--to-sec",
                    "70",
                    "--id",
                    "iter92-sexp-01",
                    "--race",
                    "Protoss",
                    "--expect-invariant",
                    "stalled_mobile_squad_frames",
                    "--output",
                    str(out_sexp),
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            txt = out_sexp.read_text(encoding="utf-8")
            self.assertIn('(incident-id . "iter92-sexp-01")', txt)
            self.assertIn('(race . "P")', txt)
            self.assertIn('(expected-invariant . "stalled_mobile_squad_frames")', txt)

            racket_bin = shutil.which("racket")
            if racket_bin:
                rkt_check = (
                    f'(let ([doc (call-with-input-file "{out_sexp}" read)]) '
                    '(unless (and (equal? (cdr (assq \'incident-id doc)) "iter92-sexp-01") '
                    '             (equal? (cdr (assq \'race doc)) "P") '
                    '             (= (cdr (assq \'frame-start doc)) 1344) '
                    '             (= (length (cdr (assq \'snapshots doc))) 2)) '
                    '  (error "invalid sexp alist")))'
                )
                chk = subprocess.run([racket_bin, "-e", rkt_check], capture_output=True, text=True)
                self.assertEqual(chk.returncode, 0, chk.stderr)

    def test_16_extract_incident_fixture_from_replay_summary_json(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            summary_json = Path(td) / "score.json"
            out_json = Path(td) / "synth_inc.json"
            summary_json.write_text(
                json.dumps({
                    "matches": [
                        {
                            "our_bot": "Mothman-T",
                            "opp_bot": "AxeFighter",
                            "end_army_val": 1200,
                            "opp_end_army_val": 900,
                            "our_w6": 48,
                            "our_bases": 3,
                            "final_posture": "attack",
                        }
                    ]
                }),
                encoding="utf-8",
            )
            doc = EXTRACT.extract_incident_fixture(
                input_path=summary_json,
                from_sec=300.0,
                to_sec=310.0,
                incident_id="iter92-tank-osc",
                race="T",
                expected_invariant="siege_unsiege_oscillations",
            )
            out_json.write_text(EXTRACT.serialize_fixture(doc, "json"), encoding="utf-8")
            self.assertEqual(doc["race"], "T")
            self.assertGreaterEqual(len(doc["snapshots"]), 2)
            self.assertEqual(doc["snapshots"][0]["frame"], doc["frame-start"])
            self.assertEqual(doc["snapshots"][-1]["frame"], doc["frame-end"])


class TestFastLoopDriver(unittest.TestCase):
    def test_17_fast_loop_driver_dry_run_without_canary(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            rep_path = Path(td) / "dry_plan.json"
            proc = subprocess.run(
                [
                    sys.executable,
                    str(DRIVER_PATH),
                    "--repo-root",
                    str(REPO_ROOT),
                    "--expect-races",
                    "Z",
                    "--dry-run",
                    "--json-report",
                    str(rep_path),
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(proc.returncode, 0)
            rep = json.loads(rep_path.read_text(encoding="utf-8"))
            self.assertTrue(rep["dry_run"])
            self.assertFalse(rep["canary_enabled"])
            self.assertEqual(rep["overall_status"], "planned")
            by_id = {s["stage_id"]: s for s in rep["stages"]}
            self.assertEqual(by_id["stage0"]["status"], "planned")
            self.assertEqual(by_id["stage1"]["status"], "planned")
            self.assertEqual(by_id["stage1_5"]["status"], "planned")
            self.assertTrue(by_id["stage1_5"]["parallel"])
            self.assertEqual(len(by_id["stage1_5"]["commands"]), 3)
            self.assertEqual(by_id["stage2"]["status"], "skipped")

    def test_18_fast_loop_driver_dry_run_with_canary(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base_json = Path(td) / "base.json"
            base_json.write_text("{}", encoding="utf-8")
            rep_path = Path(td) / "dry_canary.json"
            rc = DRIVER.main([
                "--repo-root",
                str(REPO_ROOT),
                "--canary",
                "--baseline-results",
                str(base_json),
                "--dry-run",
                "--json-report",
                str(rep_path),
            ])
            self.assertEqual(rc, 0)
            rep = json.loads(rep_path.read_text(encoding="utf-8"))
            self.assertTrue(rep["canary_enabled"])
            s2 = [s for s in rep["stages"] if s["stage_id"] == "stage2"][0]
            self.assertEqual(s2["status"], "planned")
            shell_cmd = s2["commands"][0]["shell"]
            self.assertIn("--opponents canary", shell_cmd)
            self.assertIn("-j 12", shell_cmd)
            self.assertIn("--timeout-sec 660", shell_cmd)
            self.assertIn("--schedule-order lpt", shell_cmd)
            self.assertIn("--early-stop-sprt", shell_cmd)
            self.assertIn(str(base_json.resolve()), shell_cmd)

    def test_19_fast_loop_driver_fail_fast_at_stage0_skips_all_downstream(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, fake_racket = _make_synthetic_driver_repo(root, fail_target="stage0")
            rep_path = root / "report_s0_fail.json"
            rc = DRIVER.main([
                "--repo-root",
                str(repo),
                "--arena-dir",
                str(root / "arena"),
                "--base-zo-dir",
                str(root / "base_zo"),
                "--racket-bin",
                str(fake_racket),
                "--canary",
                "--json-report",
                str(rep_path),
            ])
            self.assertNotEqual(rc, 0)
            rep = json.loads(rep_path.read_text(encoding="utf-8"))
            self.assertEqual(rep["overall_status"], "failed")
            self.assertEqual(rep["failed_stage"], "stage0")
            by_id = {s["stage_id"]: s["status"] for s in rep["stages"]}
            self.assertEqual(by_id["stage0"], "failed")
            self.assertEqual(by_id["stage1"], "skipped")
            self.assertEqual(by_id["stage1_5"], "skipped")
            self.assertEqual(by_id["stage2"], "skipped")

    def test_20_fast_loop_driver_fail_fast_at_stage1_5_parallel_blocks_canary(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, fake_racket = _make_synthetic_driver_repo(
                root, fail_target="behavioral-diff-gate.rkt"
            )
            rep_path = root / "report_s15_fail.json"
            rc = DRIVER.main([
                "--repo-root",
                str(repo),
                "--arena-dir",
                str(root / "arena"),
                "--base-zo-dir",
                str(root / "base_zo"),
                "--racket-bin",
                str(fake_racket),
                "--expect-races",
                "Z",
                "--canary",
                "--json-report",
                str(rep_path),
            ])
            self.assertNotEqual(rc, 0)
            rep = json.loads(rep_path.read_text(encoding="utf-8"))
            self.assertEqual(rep["failed_stage"], "stage1_5")
            by_id = {s["stage_id"]: s for s in rep["stages"]}
            self.assertEqual(by_id["stage0"]["status"], "passed")
            self.assertEqual(by_id["stage1"]["status"], "passed")
            self.assertEqual(by_id["stage1_5"]["status"], "failed")
            self.assertEqual(by_id["stage2"]["status"], "skipped")

            inv_lines = [
                json.loads(ln)
                for ln in (root / "invocations.jsonl").read_text(encoding="utf-8").splitlines()
                if ln.strip()
            ]
            targets = {row["target"] for row in inv_lines}
            self.assertIn("headless-macro-sim.rkt", targets)
            self.assertIn("closed-loop-stability-audit.rkt", targets)
            self.assertIn("behavioral-diff-gate.rkt", targets)
            self.assertNotIn("stage2", targets)

    def test_21_fast_loop_driver_full_pipeline_success_with_canary_and_timings(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, fake_racket = _make_synthetic_driver_repo(root, fail_target="")
            rep_path = root / "report_ok.json"
            rc = DRIVER.main([
                "--repo-root",
                str(repo),
                "--arena-dir",
                str(root / "arena"),
                "--base-zo-dir",
                str(root / "base_zo"),
                "--racket-bin",
                str(fake_racket),
                "--canary",
                "--json-report",
                str(rep_path),
            ])
            self.assertEqual(rc, 0)
            rep = json.loads(rep_path.read_text(encoding="utf-8"))
            self.assertEqual(rep["overall_status"], "passed")
            self.assertIsNone(rep["failed_stage"])
            for st in rep["stages"]:
                self.assertEqual(st["status"], "passed")
                self.assertGreaterEqual(st["wall_sec"], 0.0)


if __name__ == "__main__":
    unittest.main()
