"""Run a bounded Racket simulation from a frozen bot source snapshot."""

import argparse
import fcntl
import hashlib
import json
import math
import os
import signal
import subprocess
import tempfile
import time
from pathlib import Path

ARENA = Path(__file__).resolve().parents[1]
TOOLS = {
    "histogram": "tools/fullstack-pro-histogram-sim.rkt",
    "macro": "tools/headless-macro-sim.rkt",
}
RACES = {"P": "Protoss", "T": "Terran", "Z": "Zerg"}


def _csv(text):
    values = [value.strip() for value in text.split(",")]
    if any(not value for value in values) or len(set(values)) != len(values):
        raise argparse.ArgumentTypeError(
            "expected distinct, nonempty comma-separated values"
        )
    return values


def _run(argv, directory, env, log_path, deadline):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError(f"Time limit reached before {argv[0]} could start")
    with log_path.open("a", encoding="utf-8") as log:
        print(f"$ {argv!r}", file=log, flush=True)
        with subprocess.Popen(
            argv,
            cwd=directory,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=log,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        ) as process:
            try:
                return process.wait(timeout=remaining)
            except (
                subprocess.TimeoutExpired,
                KeyboardInterrupt,
                InterruptedError,
            ) as error:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.wait()
                if not isinstance(error, subprocess.TimeoutExpired):
                    raise
                raise TimeoutError(
                    f"Time limit reached during {argv[0]}; see {log_path}"
                ) from error


def _histogram_summary(data, episodes):
    rows = data["fullstack_sim_episodes"]
    actual = [row["episode_id"] for row in rows]
    if not rows or data["episodes_count"] != len(rows) or len(set(actual)) != len(rows):
        raise ValueError("Histogram returned an empty or inconsistent episode list")
    if episodes != ["all"] and set(actual) != set(episodes):
        raise ValueError(f"Expected histogram episodes {episodes}, received {actual}")
    if any(
        not math.isfinite(row["simulated_sec"]) or row["simulated_sec"] <= 0
        for row in rows
    ):
        raise ValueError(
            "Histogram returned a nonpositive or invalid simulated duration"
        )
    axes = data["fullstack_sim_7axis_summary"]
    if not isinstance(axes, dict) or len(axes) != 7:
        raise ValueError("Histogram did not return seven axes")
    return {
        "episodes": actual,
        "episodes_count": len(rows),
        "total_simulated_minutes": data["total_simulated_minutes"],
        "terrain_profile": data["terrain_profile"],
        "axes": axes,
    }


def _macro_summary(data, races, scripts):
    rows = data["trajectories"]
    expected = {(RACES[race], script) for race in races for script in scripts}
    observed = {(row["race"], row["script"]) for row in rows}
    if (
        observed != expected
        or len(rows) != len(expected)
        or data["trajectories_run"] != len(rows)
    ):
        raise ValueError("Macro output does not match the requested trajectories")
    failures = sum(row["passed"] is False for row in rows)
    if (
        any(type(row["passed"]) is not bool for row in rows)
        or data["trajectories_failed"] != failures
        or data["trajectories_passed"] != len(rows) - failures
        or data["passed"] is not (failures == 0)
    ):
        raise ValueError("Macro trajectory statuses disagree with the suite result")
    return {key: value for key, value in data.items() if key != "trajectories"}


def simulate(snapshot, outdir, lane, *, episodes, races, scripts, workers, timeout):
    snapshot, outdir = Path(snapshot).resolve(strict=True), Path(outdir).resolve()
    entry = snapshot / TOOLS[lane]
    if not entry.is_file():
        raise ValueError(
            f"Snapshot lacks the {lane} entry point {TOOLS[lane]}: {snapshot}"
        )

    outdir.mkdir(parents=True, exist_ok=True)
    result_path = outdir / "result.json"
    with (outdir / ".sim-worker.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if result_path.exists():
            raise FileExistsError(f"Result already exists: {result_path}")
        attempt = Path(tempfile.mkdtemp(prefix="attempt-", dir=outdir))
        raw_path = attempt / "racket.json"
        log_path = attempt / "simulation.log"

        identity = hashlib.sha256(os.fsencode(snapshot)).hexdigest()[:20]
        cache = ARENA / "cache" / "eval-loop-sim" / identity
        compiled = cache / "compiled"
        scratch = attempt / "tmp"
        compiled.mkdir(parents=True, exist_ok=True)
        scratch.mkdir()
        env = {
            **os.environ,
            "PLTCOMPILEDROOTS": f"{compiled}:",
            "TMPDIR": str(scratch),
        }
        start = time.monotonic()
        deadline = start + timeout
        with (cache / ".compile.lock").open("a") as compile_lock:
            while True:
                try:
                    fcntl.flock(compile_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if time.monotonic() >= deadline:
                        raise TimeoutError(
                            f"Time limit reached waiting for Racket compile cache {cache}"
                        )
                    time.sleep(0.1)
            if (
                _run(["raco", "make", str(entry)], attempt, env, log_path, deadline)
                != 0
            ):
                raise RuntimeError(f"Racket compilation failed; see {log_path}")

        if lane == "histogram":
            options = [
                "--episodes",
                ",".join(episodes),
                "--workers",
                str(workers),
                "--summary",
            ]
            selection = {"episodes": episodes, "workers": workers}
        else:
            options = ["--races", ",".join(races), "--scripts", ",".join(scripts)]
            selection = {"races": races, "scripts": scripts}
        rc = _run(
            ["racket", str(entry), "--json", str(raw_path), *options],
            attempt,
            env,
            log_path,
            deadline,
        )
        if not raw_path.is_file() or rc not in ({0} if lane == "histogram" else {0, 1}):
            raise RuntimeError(f"Racket {lane} simulation exited {rc}; see {log_path}")

        try:
            data = json.loads(raw_path.read_text(encoding="utf-8"))
            summary = (
                _histogram_summary(data, episodes)
                if lane == "histogram"
                else _macro_summary(data, races, scripts)
            )
            passed = None if lane == "histogram" else summary["passed"]
            if lane == "macro" and passed != (rc == 0):
                raise ValueError("Macro report disagrees with the Racket exit status")
        except (ValueError, TypeError, KeyError) as error:
            raise ValueError(
                f"Invalid {lane} simulation payload {raw_path}: {error}"
            ) from error
        result = {
            "schema_version": 1,
            "lane": lane,
            "status": "diagnostic_failed" if passed is False else "completed",
            "passed": passed,
            "snapshot": str(snapshot),
            "selection": selection,
            "elapsed_sec": round(time.monotonic() - start, 3),
            "returncode": rc,
            "artifacts": {
                "raw": raw_path.relative_to(outdir).as_posix(),
                "log": log_path.relative_to(outdir).as_posix(),
            },
            "summary": summary,
        }
        staged = attempt / "result.json"
        staged.write_text(
            json.dumps(result, indent=2, allow_nan=False) + "\n", encoding="utf-8"
        )
        staged.replace(result_path)
        return result


def _terminate(signum, frame):
    raise InterruptedError("Simulation cancelled")


def main():
    signal.signal(signal.SIGTERM, _terminate)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("snapshot", type=Path)
    parser.add_argument("outdir", type=Path)
    parser.add_argument("--lane", choices=TOOLS, required=True)
    parser.add_argument("--episodes", type=_csv, default=["mu_pvp"])
    parser.add_argument("--workers", type=int, default=1)
    parser.add_argument("--races", type=_csv, default=["P", "T", "Z"])
    parser.add_argument("--scripts", type=_csv, default=["peaceful-macro-3base"])
    parser.add_argument("--timeout", type=float, default=300)
    args = parser.parse_args()
    if args.workers < 1 or not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--workers and --timeout must be positive")
    if not set(args.races) <= RACES.keys():
        parser.error("--races expects a subset of P,T,Z")
    if "all" in args.episodes and args.episodes != ["all"]:
        parser.error("use --episodes all by itself")

    try:
        result = simulate(
            args.snapshot,
            args.outdir,
            args.lane,
            episodes=args.episodes,
            races=args.races,
            scripts=args.scripts,
            workers=args.workers,
            timeout=args.timeout,
        )
    except (OSError, RuntimeError, ValueError) as error:
        parser.exit(2, f"sim_worker: {error}\n")
    print(args.outdir / "result.json", flush=True)
    return result["returncode"]


if __name__ == "__main__":
    raise SystemExit(main())
