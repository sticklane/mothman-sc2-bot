#!/usr/bin/env python3
"""Zero-Idle-Gap Deterministic Fast-Loop Pipeline Driver (`tools/fast-loop-driver.py`).

Eliminates multi-hop swarm handoff idle gaps by chaining all pre-GPU verification
gates and the optional SPRT-gated real-SC2 canary into a single fail-fast pipeline
with per-stage wall-clock timing and structured JSON reporting:

  - Stage 0   : `tools/audit-generality-layering.py` (Gate 0.5)
  - Stage 1   : warm shared base `.zo` cache + `tools/racket-lane-test.sh` (`run-all-tests.rkt`)
  - Stage 1.5 : parallel subprocesses for `headless-macro-sim.rkt`,
                `closed-loop-stability-audit.rkt`, and `behavioral-diff-gate.rkt`
  - Stage 2   : optional (`--canary`) `tools/run-local-sc2-arena.py --opponents canary -j 12 --schedule-order lpt --early-stop-sprt`

Pure Python 3 stdlib only.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any


REPO_ROOT_DEFAULT = Path(__file__).resolve().parent.parent
DEFAULT_ARENA_DIR = Path(os.environ.get("SC2_LOCAL_ARENA_DIR", "/home/sjaconette/sc2-local-arena"))


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def format_cmd_shell(cmd: list[str]) -> str:
    return " ".join(shlex.quote(part) for part in cmd)


def resolve_tree_id(repo_root: Path) -> str:
    try:
        out = subprocess.check_output(
            ["git", "rev-parse", "--short", "HEAD"],
            cwd=repo_root,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=5,
        ).strip()
        cleaned = re.sub(r"[^A-Za-z0-9._-]+", "_", out).strip("_")
        if cleaned:
            return cleaned
    except Exception:
        pass
    return "nogit"


def resolve_base_zo_dir(repo_root: Path, explicit_dir: Path | None = None) -> Path:
    if explicit_dir is not None:
        return explicit_dir.resolve()
    env_dir = os.environ.get("MOTHMAN_BASE_ZO_DIR", "").strip()
    if env_dir:
        return Path(env_dir).resolve()
    return Path(f"/tmp/mothman-base-zo-{resolve_tree_id(repo_root)}")


def _csv_items(raw: str | None) -> list[str]:
    if not raw:
        return []
    return [tok.strip() for tok in raw.split(",") if tok.strip()]


def build_pipeline_plan(args: argparse.Namespace) -> dict[str, Any]:
    repo_root = Path(args.repo_root).resolve()
    arena_dir = Path(args.arena_dir).resolve()
    base_zo_dir = resolve_base_zo_dir(repo_root, args.base_zo_dir)
    racket_bin = args.racket_bin or (shutil.which("racket") or "racket")
    bash_bin = args.bash_bin or (shutil.which("bash") or "bash")
    python_bin = args.python_bin or sys.executable

    expect_races = (args.expect_races or "P,T,Z").strip()
    sim_races = (args.sim_races or "P,T,Z").strip()
    behavioral_baseline = (
        Path(args.behavioral_baseline).resolve()
        if args.behavioral_baseline
        else (base_zo_dir / "behavioral_baseline.sexp")
    )

    # Stage 0: Gate 0.5 Generality & Layering Audit
    stage0_cmd = [
        python_bin,
        str(repo_root / "tools" / "audit-generality-layering.py"),
        "--repo-root",
        str(repo_root),
    ]
    if args.diff_file:
        stage0_cmd.extend(["--diff-file", str(Path(args.diff_file).resolve())])
    if args.strict_gate05:
        stage0_cmd.extend([
            "--strict-pro-constants",
            "--require-all-owm-dims",
            "--require-perception",
        ])

    # Stage 1: Warm Shared Base .zo Cache + Isolated Lane Unit Tests
    lane_script = str(repo_root / "tools" / "racket-lane-test.sh")
    default_warm_candidates = [
        "lib/bot-runtime.rkt",
        "tests/run-all-tests.rkt",
        "tests/worker-saturation-policy-test.rkt",
        "tests/l66-mode-and-stealth-safety-test.rkt",
        "tools/headless-macro-sim.rkt",
        "tools/closed-loop-stability-audit.rkt",
        "tools/behavioral-diff-gate.rkt",
    ]
    warm_targets = _csv_items(args.warm_targets) or (
        [t for t in default_warm_candidates if (repo_root / t).is_file()]
        or ["lib/bot-runtime.rkt", "tests/run-all-tests.rkt"]
    )
    compile_files = _csv_items(args.compile)
    test_files = _csv_items(args.tests) or ["tests/run-all-tests.rkt"]

    stage1_commands: list[dict[str, Any]] = []
    if not args.no_warm_base:
        warm_cmd = [
            bash_bin,
            lane_script,
            "--base-zo-dir",
            str(base_zo_dir),
            "--warm-base",
            *warm_targets,
        ]
        stage1_commands.append({
            "id": "warm_base_zo",
            "argv": warm_cmd,
            "shell": format_cmd_shell(warm_cmd),
        })

    lane_cmd = [
        bash_bin,
        lane_script,
        args.lane,
        "--base-zo-dir",
        str(base_zo_dir),
    ]
    if compile_files:
        lane_cmd.extend(["--compile", *compile_files])
    lane_cmd.extend(["--", *test_files])
    stage1_commands.append({
        "id": "racket_lane_test",
        "argv": lane_cmd,
        "shell": format_cmd_shell(lane_cmd),
    })

    # Stage 1.5: Parallel Closed-Loop & Behavioral Diff Gates
    hms_cmd = [
        racket_bin,
        str(repo_root / "tools" / "headless-macro-sim.rkt"),
        "--races",
        sim_races,
    ]
    clsa_cmd = [
        racket_bin,
        str(repo_root / "tools" / "closed-loop-stability-audit.rkt"),
    ]
    if args.fixtures_dir:
        clsa_cmd.extend(["--fixtures-dir", str(Path(args.fixtures_dir).resolve())])
    bdg_cmd = [
        racket_bin,
        str(repo_root / "tools" / "behavioral-diff-gate.rkt"),
        "--check-baseline",
        str(behavioral_baseline),
        "--expect-races",
        expect_races,
        "--max-unexpected-drift",
        str(args.max_unexpected_drift),
    ]
    stage15_commands = [
        {"id": "headless_macro_sim", "argv": hms_cmd, "shell": format_cmd_shell(hms_cmd)},
        {"id": "closed_loop_stability_audit", "argv": clsa_cmd, "shell": format_cmd_shell(clsa_cmd)},
        {"id": "behavioral_diff_gate", "argv": bdg_cmd, "shell": format_cmd_shell(bdg_cmd)},
    ]

    stages: list[dict[str, Any]] = [
        {
            "stage_id": "stage0",
            "name": "Gate 0.5 Generality & Layering Audit",
            "parallel": False,
            "enabled": not args.skip_stage0,
            "commands": [
                {
                    "id": "audit_generality_layering",
                    "argv": stage0_cmd,
                    "shell": format_cmd_shell(stage0_cmd),
                }
            ],
        },
        {
            "stage_id": "stage1",
            "name": "Warm Shared Base .zo Cache & Unit Tests",
            "parallel": False,
            "enabled": not args.skip_stage1,
            "commands": stage1_commands,
        },
        {
            "stage_id": "stage1_5",
            "name": "Parallel Headless Macro, Closed-Loop Stability & Behavioral Diff Gates",
            "parallel": True,
            "enabled": not args.skip_stage1_5,
            "commands": stage15_commands,
        },
    ]

    # Stage 2: Optional Real-SC2 Canary with Matched-Pair SPRT Early-Stop
    canary_cmd = [
        python_bin,
        str(repo_root / "tools" / "run-local-sc2-arena.py"),
        "--repo-dir",
        str(repo_root),
        "--arena-dir",
        str(arena_dir),
        "--bots",
        args.bots,
        "--opponents",
        args.canary_opponents,
        "-j",
        str(args.canary_concurrency),
        "--schedule-order",
        "lpt",
        "--mothman-mode",
        args.mothman_mode,
        "--early-stop-sprt",
        "--sprt-min-matches",
        str(args.sprt_min_matches),
        "--sprt-max-net-loss",
        str(args.sprt_max_net_loss),
        "--sprt-gs-ucb",
        str(args.sprt_gs_ucb),
        "--timeout-sec",
        str(args.canary_timeout_sec),
    ]
    if args.baseline_results:
        canary_cmd.extend(["--baseline-results", str(Path(args.baseline_results).resolve())])
    if args.tag:
        canary_cmd.extend(["--tag", args.tag])
    if args.no_bench_lock:
        canary_cmd.append("--no-bench-lock")

    stages.append({
        "stage_id": "stage2",
        "name": "Real-SC2 LPT Canary with SPRT Early-Stop",
        "parallel": False,
        "enabled": bool(args.canary),
        "commands": [
            {
                "id": "sc2_canary_sprt",
                "argv": canary_cmd,
                "shell": format_cmd_shell(canary_cmd),
            }
        ],
    })

    return {
        "schema_version": 1,
        "repo_root": str(repo_root),
        "arena_dir": str(arena_dir),
        "base_zo_dir": str(base_zo_dir),
        "expect_races": expect_races,
        "canary_enabled": bool(args.canary),
        "dry_run": bool(args.dry_run),
        "behavioral_baseline": str(behavioral_baseline),
        "behavioral_baseline_explicit": bool(args.behavioral_baseline),
        "stages": stages,
    }


def _adapt_stage1_cmd_for_legacy_lane_script(
    cmd_spec: dict[str, Any],
    repo_root: Path,
    base_zo_dir: Path,
) -> tuple[list[str], dict[str, str]]:
    """Gracefully adapt --warm-base / --base-zo-dir if an older racket-lane-test.sh is present."""
    argv = list(cmd_spec["argv"])
    env = dict(os.environ)
    env["MOTHMAN_BASE_ZO_DIR"] = str(base_zo_dir)
    lane_sh = repo_root / "tools" / "racket-lane-test.sh"
    try:
        txt = lane_sh.read_text(encoding="utf-8", errors="ignore") if lane_sh.is_file() else ""
    except Exception:
        txt = ""

    if "--warm-base" in txt and "--base-zo-dir" in txt:
        return argv, env

    if cmd_spec["id"] == "warm_base_zo":
        idx = argv.index("--warm-base")
        targets = [t for t in argv[idx + 1:] if (repo_root / t).is_file()]
        base_zo_dir.mkdir(parents=True, exist_ok=True)
        raco_bin = shutil.which("raco") or "raco"
        env["PLTCOMPILEDROOTS"] = f"{base_zo_dir}:"
        return ([raco_bin, "make", *targets] if targets else [sys.executable, "-c", "pass"]), env

    filtered: list[str] = []
    skip_next = False
    for tok in argv:
        if skip_next:
            skip_next = False
            continue
        if tok == "--base-zo-dir":
            skip_next = True
            continue
        filtered.append(tok)
    return filtered, env


def _run_sequential_stage(
    stage: dict[str, Any],
    repo_root: Path,
    base_zo_dir: Path,
    stage_timeout_sec: int,
) -> dict[str, Any]:
    t0 = time.monotonic()
    cmd_results: list[dict[str, Any]] = []
    stage_rc = 0

    for cspec in stage["commands"]:
        c_t0 = time.monotonic()
        argv = list(cspec["argv"])
        env = dict(os.environ)
        if stage["stage_id"] == "stage1":
            argv, env = _adapt_stage1_cmd_for_legacy_lane_script(cspec, repo_root, base_zo_dir)
        print(f"[{stage['stage_id']}:{cspec['id']}] $ {format_cmd_shell(argv)}", flush=True)
        try:
            proc = subprocess.run(
                argv,
                cwd=repo_root,
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=stage_timeout_sec,
            )
            rc = proc.returncode
            out_txt = proc.stdout or ""
            err_txt = proc.stderr or ""
        except subprocess.TimeoutExpired as exc:
            rc = 124
            out_txt = (exc.stdout.decode("utf-8", "replace") if isinstance(exc.stdout, bytes) else (exc.stdout or ""))
            err_txt = (exc.stderr.decode("utf-8", "replace") if isinstance(exc.stderr, bytes) else (exc.stderr or ""))
        c_wall = round(time.monotonic() - c_t0, 3)
        if out_txt.strip():
            print(out_txt.rstrip(), flush=True)
        if err_txt.strip():
            print(err_txt.rstrip(), file=sys.stderr, flush=True)
        cmd_results.append({
            "id": cspec["id"],
            "argv": argv,
            "shell": format_cmd_shell(argv),
            "returncode": rc,
            "ok": rc == 0,
            "wall_sec": c_wall,
            "stdout_tail": "\n".join(out_txt.splitlines()[-20:]),
            "stderr_tail": "\n".join(err_txt.splitlines()[-20:]),
        })
        if rc != 0:
            stage_rc = rc
            break

    wall_sec = round(time.monotonic() - t0, 3)
    return {
        "stage_id": stage["stage_id"],
        "name": stage["name"],
        "parallel": False,
        "status": "passed" if stage_rc == 0 else "failed",
        "returncode": stage_rc,
        "wall_sec": wall_sec,
        "commands": cmd_results,
    }


def _maybe_autoseed_behavioral_baseline(
    plan: dict[str, Any],
    repo_root: Path,
    compiled_roots: str,
) -> None:
    if plan.get("behavioral_baseline_explicit"):
        return
    bpath = Path(plan["behavioral_baseline"])
    if bpath.is_file():
        return
    bdg_script = repo_root / "tools" / "behavioral-diff-gate.rkt"
    if not bdg_script.is_file():
        return
    racket_bin = shutil.which("racket") or "racket"
    bpath.parent.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ)
    env["PLTCOMPILEDROOTS"] = compiled_roots
    subprocess.run(
        [racket_bin, str(bdg_script), "--write-baseline", str(bpath)],
        cwd=repo_root,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=120,
        check=False,
    )


def _run_parallel_stage(
    stage: dict[str, Any],
    plan: dict[str, Any],
    repo_root: Path,
    base_zo_dir: Path,
    stage_timeout_sec: int,
) -> dict[str, Any]:
    t0 = time.monotonic()
    ephemeral_zo = Path(tempfile.mkdtemp(prefix="zo-fast-loop-s15-"))
    if base_zo_dir.is_dir() and any(base_zo_dir.iterdir()):
        compiled_roots = f"{ephemeral_zo}:{base_zo_dir}:"
    else:
        compiled_roots = f"{ephemeral_zo}:"

    try:
        if stage["stage_id"] == "stage1_5":
            _maybe_autoseed_behavioral_baseline(plan, repo_root, compiled_roots)

        procs: list[tuple[dict[str, Any], subprocess.Popen[str], float]] = []
        for cspec in stage["commands"]:
            argv = list(cspec["argv"])
            env = dict(os.environ)
            env["PLTCOMPILEDROOTS"] = compiled_roots
            print(f"[{stage['stage_id']}:{cspec['id']} ||] $ {format_cmd_shell(argv)}", flush=True)
            proc = subprocess.Popen(
                argv,
                cwd=repo_root,
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            procs.append((cspec, proc, time.monotonic()))

        cmd_results: list[dict[str, Any]] = []
        stage_rc = 0
        deadline = t0 + max(1, stage_timeout_sec)

        for cspec, proc, start_m in procs:
            rem = max(0.5, deadline - time.monotonic())
            try:
                out_txt, err_txt = proc.communicate(timeout=rem)
                rc = proc.returncode
            except subprocess.TimeoutExpired:
                proc.kill()
                out_txt, err_txt = proc.communicate()
                rc = 124
            c_wall = round(time.monotonic() - start_m, 3)
            if out_txt and out_txt.strip():
                print(out_txt.rstrip(), flush=True)
            if err_txt and err_txt.strip():
                print(err_txt.rstrip(), file=sys.stderr, flush=True)
            cmd_results.append({
                "id": cspec["id"],
                "argv": list(cspec["argv"]),
                "shell": cspec["shell"],
                "returncode": rc,
                "ok": rc == 0,
                "wall_sec": c_wall,
                "stdout_tail": "\n".join((out_txt or "").splitlines()[-20:]),
                "stderr_tail": "\n".join((err_txt or "").splitlines()[-20:]),
            })
            if rc != 0 and stage_rc == 0:
                stage_rc = rc
    finally:
        shutil.rmtree(ephemeral_zo, ignore_errors=True)

    wall_sec = round(time.monotonic() - t0, 3)
    return {
        "stage_id": stage["stage_id"],
        "name": stage["name"],
        "parallel": True,
        "status": "passed" if stage_rc == 0 else "failed",
        "returncode": stage_rc,
        "wall_sec": wall_sec,
        "commands": cmd_results,
    }


def execute_pipeline(plan: dict[str, Any], stage_timeout_sec: int = 1800) -> dict[str, Any]:
    started_at = utc_now_iso()
    t_total = time.monotonic()
    repo_root = Path(plan["repo_root"])
    base_zo_dir = Path(plan["base_zo_dir"])

    if plan["dry_run"]:
        stage_reports: list[dict[str, Any]] = []
        for st in plan["stages"]:
            stage_reports.append({
                "stage_id": st["stage_id"],
                "name": st["name"],
                "parallel": st["parallel"],
                "status": "planned" if st["enabled"] else "skipped",
                "returncode": 0,
                "wall_sec": 0.0,
                "commands": st["commands"],
            })
        return {
            "schema_version": 1,
            "started_at": started_at,
            "finished_at": utc_now_iso(),
            "dry_run": True,
            "canary_enabled": plan["canary_enabled"],
            "repo_root": plan["repo_root"],
            "arena_dir": plan["arena_dir"],
            "base_zo_dir": plan["base_zo_dir"],
            "expect_races": plan["expect_races"],
            "overall_status": "planned",
            "failed_stage": None,
            "returncode": 0,
            "total_wall_sec": 0.0,
            "stages": stage_reports,
        }

    stage_reports = []
    overall_rc = 0
    failed_stage: str | None = None

    for st in plan["stages"]:
        if not st["enabled"]:
            stage_reports.append({
                "stage_id": st["stage_id"],
                "name": st["name"],
                "parallel": st["parallel"],
                "status": "skipped",
                "returncode": 0,
                "wall_sec": 0.0,
                "commands": st["commands"],
            })
            continue

        if overall_rc != 0:
            stage_reports.append({
                "stage_id": st["stage_id"],
                "name": st["name"],
                "parallel": st["parallel"],
                "status": "skipped",
                "returncode": 0,
                "wall_sec": 0.0,
                "commands": st["commands"],
            })
            continue

        if st["parallel"]:
            s_rep = _run_parallel_stage(st, plan, repo_root, base_zo_dir, stage_timeout_sec)
        else:
            s_rep = _run_sequential_stage(st, repo_root, base_zo_dir, stage_timeout_sec)
        stage_reports.append(s_rep)
        if s_rep["returncode"] != 0:
            overall_rc = int(s_rep["returncode"])
            failed_stage = st["stage_id"]
            print(
                f"[fast-loop-driver] FAIL-FAST at {st['stage_id']} ({st['name']}), "
                f"rc={overall_rc}, wall={s_rep['wall_sec']:.2f}s",
                file=sys.stderr,
                flush=True,
            )

    total_wall = round(time.monotonic() - t_total, 3)
    return {
        "schema_version": 1,
        "started_at": started_at,
        "finished_at": utc_now_iso(),
        "dry_run": False,
        "canary_enabled": plan["canary_enabled"],
        "repo_root": plan["repo_root"],
        "arena_dir": plan["arena_dir"],
        "base_zo_dir": plan["base_zo_dir"],
        "expect_races": plan["expect_races"],
        "overall_status": "passed" if overall_rc == 0 else "failed",
        "failed_stage": failed_stage,
        "returncode": overall_rc,
        "total_wall_sec": total_wall,
        "stages": stage_reports,
    }


def format_pipeline_summary(report: dict[str, Any]) -> str:
    mode_lbl = "DRY-RUN PLAN" if report["dry_run"] else f"RESULT: {report['overall_status'].upper()}"
    lines = [
        "=" * 88,
        f"FAST-LOOP DRIVER ({mode_lbl}) | total_wall={report['total_wall_sec']:.2f}s | rc={report['returncode']}",
        f"repo={report['repo_root']} | base_zo={report['base_zo_dir']} | expect_races={report['expect_races']}",
        "-" * 88,
    ]
    for st in report["stages"]:
        par_tag = " [PARALLEL]" if st["parallel"] else ""
        lines.append(
            f"  [{st['stage_id']:<8}] {st['status'].upper():<8} ({st['wall_sec']:>6.2f}s){par_tag} {st['name']}"
        )
        for cmd in st["commands"]:
            c_wall = f" [{cmd['wall_sec']:.2f}s rc={cmd['returncode']}]" if "wall_sec" in cmd else ""
            lines.append(f"      $ {cmd['shell']}{c_wall}")
    lines.append("=" * 88)
    return "\n".join(lines) + "\n"


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Zero-idle-gap deterministic pre-GPU + optional SPRT canary pipeline driver."
    )
    parser.add_argument("--repo-root", type=Path, default=REPO_ROOT_DEFAULT, help="Mothman repository root")
    parser.add_argument("--arena-dir", type=Path, default=DEFAULT_ARENA_DIR, help="External SC2 local arena dir")
    parser.add_argument("--diff-file", type=Path, default=None, help="Optional diff patch file for Gate 0.5")
    parser.add_argument("--strict-gate05", action="store_true", help="Pass strict pro-constants/OWM/perception flags to Gate 0.5")
    parser.add_argument("--base-zo-dir", type=Path, default=None, help="Explicit shared read-only base .zo cache dir")
    parser.add_argument("--no-warm-base", action="store_true", help="Skip Stage 1 base .zo cache warm step")
    parser.add_argument("--warm-targets", default=None, help="Comma-separated .rkt targets for --warm-base")
    parser.add_argument("--lane", default="fast-loop", help="Lane identifier for tools/racket-lane-test.sh")
    parser.add_argument("--compile", default=None, help="Comma-separated modified .rkt files for Stage 1 --compile")
    parser.add_argument("--tests", default="tests/run-all-tests.rkt", help="Comma-separated .rkt test files for Stage 1")
    parser.add_argument("--sim-races", default="P,T,Z", help="Races for headless-macro-sim.rkt (default: P,T,Z)")
    parser.add_argument("--expect-races", default="P,T,Z", help="Expected changed races for behavioral-diff-gate.rkt")
    parser.add_argument("--behavioral-baseline", type=Path, default=None, help="Baseline .sexp path for behavioral-diff-gate.rkt")
    parser.add_argument("--max-unexpected-drift", type=float, default=0.0, help="Max unexpected cross-race drift ratio (default: 0.0)")
    parser.add_argument("--fixtures-dir", type=Path, default=None, help="Optional incident fixtures dir for closed-loop-stability-audit.rkt")
    parser.add_argument("--canary", action="store_true", help="Enable Stage 2 real-SC2 LPT canary with SPRT early-stop")
    parser.add_argument("--bots", default="Mothman-Z,Mothman-T,Mothman-P", help="Mothman bots for Stage 2 canary")
    parser.add_argument("--canary-opponents", default="canary", help="Opponent selection for Stage 2 (default: canary)")
    parser.add_argument("-j", "--canary-concurrency", type=int, default=12, help="Stage 2 concurrency (default: 12)")
    parser.add_argument("--canary-timeout-sec", type=int, default=660, help="Stage 2 per-match wall-clock timeout in seconds (default: 660)")
    parser.add_argument("--mothman-mode", choices=["zip", "elf", "source"], default="source", help="Stage 2 Mothman mode (default: source)")
    parser.add_argument("--baseline-results", type=Path, default=None, help="Baseline results/score path for Stage 2 SPRT")
    parser.add_argument("--sprt-min-matches", type=int, default=10, help="Stage 2 SPRT minimum matches (default: 10)")
    parser.add_argument("--sprt-max-net-loss", type=float, default=3.0, help="Stage 2 SPRT max paired net loss (default: 3)")
    parser.add_argument("--sprt-gs-ucb", type=float, default=-1.5, help="Stage 2 SPRT GS UCB threshold (default: -1.5)")
    parser.add_argument("--tag", default=None, help="Optional run tag for Stage 2 canary")
    parser.add_argument("--no-bench-lock", action="store_true", help="Pass --no-bench-lock to Stage 2 canary")
    parser.add_argument("--skip-stage0", action="store_true", help="Skip Stage 0 Gate 0.5")
    parser.add_argument("--skip-stage1", action="store_true", help="Skip Stage 1 unit tests")
    parser.add_argument("--skip-stage1-5", action="store_true", help="Skip Stage 1.5 closed-loop & behavioral diff gates")
    parser.add_argument("--stage-timeout-sec", type=int, default=1800, help="Per-stage wall-clock timeout in seconds")
    parser.add_argument("--python-bin", default=None, help="Override Python executable path")
    parser.add_argument("--racket-bin", default=None, help="Override Racket executable path")
    parser.add_argument("--bash-bin", default=None, help="Override Bash executable path")
    parser.add_argument("--dry-run", action="store_true", help="Print planned stage commands and JSON plan without executing")
    parser.add_argument("--json-report", type=Path, default=None, help="Write structured pipeline report JSON to path")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)
    plan = build_pipeline_plan(args)
    report = execute_pipeline(plan, stage_timeout_sec=args.stage_timeout_sec)

    print(format_pipeline_summary(report), end="", flush=True)
    if args.dry_run:
        print(json.dumps(report, indent=2), flush=True)

    if args.json_report is not None:
        args.json_report.parent.mkdir(parents=True, exist_ok=True)
        args.json_report.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    return int(report["returncode"])


if __name__ == "__main__":
    sys.exit(main())
