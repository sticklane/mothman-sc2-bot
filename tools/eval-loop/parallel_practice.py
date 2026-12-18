"""Plan or run a paired two-base experiment outside the release queue."""

import argparse
import json
import subprocess
import sys
import tempfile
from pathlib import Path

import freeze
from drill_worker import valid_start, write_json
from loop import read
from tactics import summarize
from withdrawal import SCENARIOS, analyze

HERE = Path(__file__).resolve().parent


def snapshot(folder, name):
    """Accept only attributable, unmodified arena snapshots."""
    if not name or Path(name).name != name:
        raise ValueError("expected a snapshot name")
    path = (folder / name).resolve()
    if path.parent != folder or read(path / ".snapshot_meta.json")["rev_id"] != name:
        raise ValueError("unexpected snapshot location or revision")
    if freeze.index(path, name.startswith("ec090125-")) != read(path / "identity.json"):
        raise ValueError(f"snapshot changed: {path}")
    return path


def plan(
    arena,
    seed,
    baseline,
    candidate,
    harness=None,
    start=None,
    transfer=None,
    guard=None,
    withdrawal=None,
):
    if sum(bool(option) for option in (guard, transfer, withdrawal)) > 1:
        raise ValueError("select one experiment")
    if start is not None and not valid_start(start):
        raise ValueError("expected two finite start coordinates")
    if not 0 < seed < 2**32:
        raise ValueError("seed must be a positive uint32")
    root = arena / "eval-loop/runtime"
    freeze.BASE = root / "base-ec090125"
    freeze.ROOT = arena / "snapshots/eval-loop"
    if not baseline:
        baseline = read(root / "status.json")["baseline"]
    if not candidate:
        candidate = freeze.freeze(HERE.parents[1]).name
    if candidate == baseline:
        raise ValueError("choose distinct snapshots")
    arms = {
        k: snapshot(freeze.ROOT, name)
        for k, name in (("baseline", baseline), ("candidate", candidate))
    }
    shared = snapshot(freeze.ROOT, harness) if harness else arms["candidate"]
    runner = shared / "tools/sc2-tactics-arena.py"
    catalog = runner.with_name(
        "withdrawal.json"
        if withdrawal
        else "parallel-guards.json"
        if guard
        else "parallel-transfer.json"
        if transfer
        else "parallel-defense.json"
    )
    ids = [
        s["id"]
        for s in read(catalog)["scenarios"]
        if (not transfer or s["our_race"] == transfer)
        and (not guard or s["id"] == guard)
        and (not withdrawal or withdrawal in ("all", s["id"]))
    ]
    if withdrawal == "all":
        if len(set(ids)) != 6 or len(ids) != 6:
            raise ValueError("expected six distinct withdrawal scenarios")
    elif len(ids) != 1:
        raise ValueError("expected one two-base scenario for the selected race")
    subprocess.run(
        [
            sys.executable,
            "-B",
            str(runner),
            "--scenarios",
            str(catalog),
            "--validate",
            "--suite",
            "all",
        ],
        check=True,
        stdout=sys.stderr,
    )
    checks = root / "checks"
    checks.mkdir(exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="two-bases-", dir=checks))
    write_json(out / "ids.json", {"scenario_ids": ids})
    if start is not None:
        write_json(out / "starts.json", {sid: start for sid in ids})
    commands = {}
    for arm, path in arms.items():
        cmd = [
            sys.executable,
            "-B",
            str(HERE / "drill_worker.py"),
            str(path),
            str(out / arm),
            "--ids",
            str(out / "ids.json"),
            "--arena-dir",
            str(arena),
            "--catalog",
            str(catalog),
            "--paired-runner",
            str(runner),
            "--duel-seed",
            str(seed),
            "--workers",
            "1",
        ]
        if arm == "candidate":
            cmd.extend(["--paired-reference", str(out / "baseline/arena.json")])
        elif start is not None:
            cmd.extend(["--repeat-starts", str(out / "starts.json")])
        commands[arm] = cmd
        preview = subprocess.check_output([*cmd, "--plan-only"], text=True)
        write_json(out / f"{arm}-plan.json", json.loads(preview))
    write_json(out / "commands.json", commands)
    return out, commands


def check_start(out):
    # The arena plays its final lobby even if the requested side never appeared.
    if (out / "starts.json").exists():
        rows = read(out / "baseline/arena.json")["scenarios"]
        actual = {row["id"]: row.get("p1_start_xy") for row in rows}
        if actual != read(out / "starts.json"):
            raise RuntimeError(
                f"control missed requested spawn, inspect {out}/baseline"
            )


def run(out, commands):
    native = freeze.daemon(freeze.BASE)
    for arm in ("baseline", "candidate"):
        cmd = commands[arm]
        expected = read(out / f"{arm}-plan.json")
        path = snapshot(freeze.ROOT, Path(expected["snapshot"]).name)
        if (
            json.loads(subprocess.check_output([*cmd, "--plan-only"], text=True))
            != expected
        ):
            raise RuntimeError(f"inputs changed since planning {arm}")
        if not native.precompile_snapshot_bytecode(path, jobs=2):
            raise RuntimeError(f"failed to compile {path}")
        subprocess.run(cmd, check=True)
        if arm == "baseline":
            check_start(out)
    rows = summarize(out / "candidate/arena.json", out / "baseline/arena.json")
    write_json(out / "comparison.json", rows)
    ids = set(read(out / "ids.json")["scenario_ids"])
    if ids & SCENARIOS.keys():
        revisions = [
            Path(read(out / f"{arm}-plan.json")["snapshot"]).name
            for arm in ("baseline", "candidate")
        ]
        study = analyze(out, *revisions)
        write_json(out / "withdrawal.json", study)
        if (
            study["excluded"]
            or study["unmatched"]
            or {p["scenario"] for p in study["pairs"]} != ids
        ):
            raise RuntimeError(
                f"incomplete withdrawal comparison, inspect {out}/withdrawal.json"
            )
    if {r["id"] for r in rows} != ids or any(r["delta"] is None for r in rows):
        raise RuntimeError(
            f"incomplete or excluded pair, inspect {out}/comparison.json"
        )


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("arena", type=Path, help="local arena directory")
    p.add_argument("--seed", type=int, required=True)
    p.add_argument("--baseline", help="snapshot name, defaults to evaluator baseline")
    p.add_argument(
        "--candidate", help="snapshot name, defaults to freezing this source tree"
    )
    p.add_argument(
        "--harness", help="shared runner and catalog snapshot, defaults to candidate"
    )
    p.add_argument(
        "--start",
        type=float,
        nargs=2,
        metavar=("X", "Y"),
        help="require this map spawn for the baseline and match it in the candidate",
    )
    p.add_argument(
        "--run", action="store_true", help="execute both arms after planning"
    )
    panel = p.add_mutually_exclusive_group()
    panel.add_argument("--guard", help="exact scenario ID from parallel-guards.json")
    panel.add_argument(
        "--transfer",
        choices=("Terran", "Zerg"),
        help="run a synthetic defense for this race",
    )
    panel.add_argument("--withdrawal", help="exact ID from withdrawal.json or all")
    args = p.parse_args()
    out, commands = plan(
        args.arena.resolve(),
        args.seed,
        args.baseline,
        args.candidate,
        args.harness,
        args.start,
        args.transfer,
        args.guard,
        args.withdrawal,
    )
    print(out, flush=True)
    if args.run:
        run(out, commands)


if __name__ == "__main__":
    main()
