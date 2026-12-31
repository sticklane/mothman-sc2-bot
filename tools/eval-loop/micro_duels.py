"""Stage frozen bot packages and run captured pro micro duels."""

import argparse
import hashlib
import json
import math
import re
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor, as_completed
from fnmatch import fnmatchcase
from pathlib import Path

import storage_guard

RACES = {"Protoss": "P", "Terran": "T", "Zerg": "Z"}
POLICY_CHOICES = ("default", "pro-imitation", "pro-hybrid")
REPO = Path(__file__).resolve().parents[2]
DEFAULT_MAP = "AcropolisAIE.SC2Map"


def read_json(path):
    return json.loads(path.read_bytes())


def write_json(path, data):
    with path.open("x") as stream:
        print(json.dumps(data, indent=2), file=stream)


def basename(name):
    return isinstance(name, str) and re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._-]*", name)


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def load_roster(arena):
    roster = read_json(arena / "bots" / "roster.json")
    if not isinstance(roster, list) or not roster:
        raise ValueError(f"expected a bot roster in {arena}")
    by_name = {}
    for bot in roster:
        name = bot["name"]
        if not basename(name) or name in by_name:
            raise ValueError(f"invalid or duplicate bot profile {name}")
        by_name[name] = bot
    return by_name


def entrypoint(arena, bot):
    root = (arena / "bots").resolve()
    directory = (root / bot["name"]).resolve()
    entry = bot["entrypoint"]
    if directory.parent != root or not basename(entry):
        raise ValueError(f"invalid package path for {bot['name']}")
    source = directory / entry
    if source.is_symlink() or not source.is_file():
        raise ValueError(f"missing package entry point {source}")
    return source


def stage(arena, binary, out):
    """Copy each native profile's invocation and replace the shared executable."""
    if not binary.is_file():
        raise ValueError(f"missing native matchplay executable {binary}")
    wrappers = []
    checksum = digest(binary)
    for bot in load_roster(arena).values():
        wrapper = entrypoint(arena, bot)
        lines = [
            line
            for line in wrapper.read_text().splitlines()
            if line.startswith("exec ./matchplay ")
        ]
        if (
            bot["type"] != "cpplinux"
            or len(lines) != 1
            or bot["entrypoint"] == "matchplay"
        ):
            raise ValueError(f"expected one native profile invocation in {wrapper}")
        wrappers.append((dict(bot, sha256=checksum), lines[0]))
    out.mkdir(parents=True, exist_ok=False)
    for bot, invocation in wrappers:
        package = out / "bots" / bot["name"]
        package.mkdir(parents=True)
        wrapper = package / bot["entrypoint"]
        wrapper.write_text(
            '#!/bin/sh\nset -eu\ncd "$(dirname "$0")"\n' + invocation + "\n"
        )
        wrapper.chmod(0o755)
        matchplay = package / "matchplay"
        storage_guard.stage_asset(binary, matchplay)
        matchplay.chmod(0o755)
        if digest(matchplay) != checksum:
            raise ValueError("native matchplay changed during staging")
    write_json(out / "bots" / "roster.json", [bot for bot, _ in wrappers])


def select_cases(path, names):
    catalog = read_json(path)
    if catalog.get("schema_version") != 3 or not isinstance(
        catalog.get("scenarios"), list
    ):
        raise ValueError("expected a schema-version 3 scenario catalog")
    ids = set()
    cases = []
    for case in catalog["scenarios"]:
        name = case["id"]
        if not basename(name) or name in ids:
            raise ValueError(f"invalid or duplicate scenario id {name}")
        ids.add(name)
        if not names or any(fnmatchcase(name, pattern) for pattern in names):
            if case["our_race"] not in RACES or case["enemy_race"] not in RACES:
                raise ValueError(f"expected concrete races for {name}")
            cases.append(case)
    missing = [
        pattern
        for pattern in names
        if not any(fnmatchcase(name, pattern) for name in ids)
    ]
    if missing or not cases:
        raise ValueError(f"scenario selection did not match: {missing or names}")
    return cases


def starting_position(reference, name):
    if reference is None:
        return None
    if not basename(name):
        raise ValueError("invalid reference case ID")
    scenarios = read_json(reference / name / "arena.json")["scenarios"]
    if len(scenarios) != 1 or scenarios[0]["id"] != name:
        raise ValueError(f"expected one reference result for {name}")
    point = scenarios[0]["p1_start_xy"]
    if (
        not isinstance(point, list)
        or len(point) != 2
        or any(type(x) not in (int, float) or not math.isfinite(x) for x in point)
    ):
        raise ValueError(f"invalid reference start for {name}")
    return point


def profile(arena, roster, race, suffix):
    name = f"Mothman-{RACES[race]}{suffix}"
    bot = roster.get(name)
    if not bot or bot["race"] != RACES[race]:
        raise ValueError(f"missing {race} profile {name} in {arena}")
    entrypoint(arena, bot)
    return name


def prepare_case(args, row, own, rivals):
    case = dict(row)
    name = case["id"]
    seed = args.seed
    if seed is None:
        origin = case.get("origin_match_id", "")
        if re.fullmatch("[a-fA-F0-9]{7,64}", origin):
            seed = int(origin[:7], 16) or 1
        elif isinstance(case.get("duel_seed"), int) and 0 < case["duel_seed"] < 2**32:
            seed = case["duel_seed"]
        else:
            raise ValueError(f"{name} requires a replay hash or --seed")
    case_map = case.get("map") or args.map
    if (
        not basename(case_map)
        or not case_map.endswith(".SC2Map")
        or not (args.maps_dir / case_map).is_file()
    ):
        raise ValueError(f"expected an existing SC2Map basename in --maps-dir for {name}: {case_map}")
    target = args.output / name
    bot = profile(args.arena, own, case["our_race"], args.profile_suffix)
    rival = args.mode == "live"
    command = [
        sys.executable,
        "-B",
        str(args.runner),
        "--repo-dir",
        str(args.repo_dir),
        "--arena-dir",
        str(args.arena),
        "--maps-dir",
        str(args.maps_dir),
        "--map",
        case_map,
        "--mode",
        "duel",
        "--opponent",
        "self" if rival else "dummy",
        "--duel-seed",
        str(seed),
        "--suite",
        "all",
        "--race",
        "all",
        "--step-size",
        "4",
        "--workers",
        "1",
        "--scenario-ids",
        name,
        "--scenarios",
        str(target / "case.json"),
        "--out",
        str(target / "arena.json"),
        "--save-replays-dir",
        str(target / "replays"),
        "--capture-inputs",
        "--challenger",
        bot,
    ]
    if args.two_base_release_loop is not None:
        command.extend(["--two-base-release-loop", str(args.two_base_release_loop)])
    if rival:
        # Hall-first timing is a scripted attack directive. A live rival
        # receives the same roster and terrain and makes its own decisions.
        case.pop("p2_hall_focus_loops", None)
        opponent = profile(
            args.rival_arena, rivals, case["enemy_race"], args.rival_profile_suffix
        )
        command.extend(["--rival-arena", str(args.rival_arena), "--rival", opponent])
    for attr, flag in (
        ("p1_policy", "--p1-policy"),
        ("p2_policy", "--p2-policy"),
        ("pro_weights", "--pro-weights"),
        ("p1_pro_weights", "--p1-pro-weights"),
        ("p2_pro_weights", "--p2-pro-weights"),
        ("p1_temperature", "--p1-temperature"),
        ("p2_temperature", "--p2-temperature"),
        ("p1_pro_seed", "--p1-pro-seed"),
        ("p2_pro_seed", "--p2-pro-seed"),
    ):
        val = getattr(args, attr, None)
        if val is not None and str(val) != "":
            command.extend([flag, str(val)])
    if getattr(args, "log_pro_trajectories", False):
        command.extend(["--log-pro-trajectories", "--pro-traj-dir", str(target)])
    # Isolated controls inherit the parent battle's map orientation.
    start = starting_position(args.start_from, case.get("start_from_id", name))
    if start is not None:
        command.extend(["--start-file", str(target / "start.json")])
    return target, case, start, command


def validate_capture(target, case, result, *, requested_start=None):
    if result.get("error"):
        raise ValueError(str(result["error"]))
    if requested_start is not None and result.get("p1_start_xy") != requested_start:
        raise ValueError("arena did not reproduce the requested starting position")
    replays = list((target / "replays").glob("*.SC2Replay"))
    if len(replays) != 1 or not replays[0].stat().st_size:
        raise ValueError("expected one saved replay")
    name = result.get("duel_inputs")
    if not basename(name):
        raise ValueError("missing duel input capture")
    capture = target / "replays" / name
    games = read_json(capture / "contacts.json")["games"]
    if len(games) != 1:
        raise ValueError("expected one captured game")
    (game,) = games
    start = result["start_loop"]
    if (
        game["sha"] != digest(replays[0])
        or game["name"] != case["id"]
        or game["side"] != 1
        or game["start"] != start
        or start not in game["wire_ticks"]
        or game.get("race") != case["our_race"]
        or not basename(game["mid"])
    ):
        raise ValueError("replay and captured duel inputs disagree")
    frames = capture / game["mid"]
    if any(
        not (frames / filename).is_file()
        for filename in ("info.pb", "data.pb", f"{start}.pb", "sent.json")
    ):
        raise ValueError("capture is missing opening observations or orders")
    if case.get("p1_natural_units") and result.get("two_base_valid") is not True:
        raise ValueError(
            f"two-base validation failed: {result.get('two_base_errors', [])}"
        )
    if "Zerg" in (case["our_race"], case["enemy_race"]):
        from fight_history import check_opening, read_replay

        check_opening(read_replay(replays[0]), start)


def require_capture_space(output):
    """Protect the arena volume without imposing its reserve on separate drives."""
    arena = storage_guard.ARENA
    if not arena.is_dir() or output.stat().st_dev != arena.stat().st_dev:
        return
    free = shutil.disk_usage(output).free
    if free < storage_guard.PAUSE_GIB * storage_guard.GIB:
        raise OSError(
            f"Cannot start capture in {output}. The arena volume has "
            f"{free / storage_guard.GIB:.2f} GiB free and requires at least "
            f"{storage_guard.PAUSE_GIB} GiB."
        )


def run_case(plan):
    target, case, start, command = plan
    report = {"id": case["id"]}
    try:
        require_capture_space(target.parent)
        target.mkdir()
        write_json(target / "case.json", {"schema_version": 3, "scenarios": [case]})
        write_json(target / "cmd.json", command)
        if start is not None:
            write_json(target / "start.json", {case["id"]: start})
        with (target / "log").open("x") as log:
            response = subprocess.run(
                command, stdout=log, stderr=subprocess.STDOUT, check=False
            )
        if response.returncode:
            raise ValueError(
                f"arena exited {response.returncode}; see {target / 'log'}"
            )
        scenarios = read_json(target / "arena.json")["scenarios"]
        if len(scenarios) != 1 or scenarios[0]["id"] != case["id"]:
            raise ValueError("arena returned a different scenario")
        (result,) = scenarios
        report.update(
            {
                key: result.get(key)
                for key in (
                    "win_type",
                    "two_base_valid",
                    "start_loop",
                    "end_loop",
                    "duel_inputs",
                )
            }
        )
        validate_capture(target, case, result, requested_start=start)
    except (KeyError, OSError, TypeError, ValueError) as error:
        return dict(report, status="failed", error=str(error))
    return dict(report, status="ok")


def _validate_run_args(args):
    if args.jobs < 1 or (args.seed is not None and not 0 < args.seed < 2**32):
        raise ValueError("--jobs must be positive and --seed must be a positive uint32")
    release = args.two_base_release_loop
    if release is not None and (release <= 0 or release % 4):
        raise ValueError("--two-base-release-loop must be a positive multiple of four")
    if (args.mode == "live") != (args.rival_arena is not None):
        raise ValueError("--rival-arena is required for live mode only")
    if not args.runner.is_file() or not args.repo_dir.is_dir():
        raise ValueError("missing arena runner or repository snapshot")
    if (
        not basename(args.map)
        or not args.map.endswith(".SC2Map")
        or not (args.maps_dir / args.map).is_file()
    ):
        raise ValueError("expected an existing SC2Map basename in --maps-dir")
    if args.output.exists():
        raise ValueError("choose a fresh output directory")
    for attr in ("pro_weights", "p1_pro_weights", "p2_pro_weights"):
        wpath = getattr(args, attr, None)
        if wpath is not None and not Path(wpath).is_file():
            raise ValueError(f"missing pro weights file for --{attr.replace('_', '-')}: {wpath}")
    for attr in ("p1_temperature", "p2_temperature"):
        temp = getattr(args, attr, None)
        if temp is not None and (not math.isfinite(temp) or temp < 0.0):
            raise ValueError(f"--{attr.replace('_', '-')} must be finite and >= 0")
    for attr in ("p1_pro_seed", "p2_pro_seed"):
        pseed = getattr(args, attr, None)
        if pseed is not None and pseed < 0:
            raise ValueError(f"--{attr.replace('_', '-')} must be non-negative")
    for attr in ("p1_policy", "p2_policy"):
        pol = getattr(args, attr, None)
        if pol is not None and pol not in POLICY_CHOICES:
            raise ValueError(f"invalid {attr}: {pol}")
    if args.mode not in ("fixed", "live"):
        raise ValueError(f"invalid mode: {args.mode}")
    for attr in ("profile_suffix", "rival_profile_suffix"):
        if getattr(args, attr) not in ("", "R"):
            raise ValueError(f"invalid {attr}: {getattr(args, attr)}")


def _case_lpt_key(job_idx, plan):
    _, case, _, _ = plan
    max_loops = int(case.get("max_loops") or 0)
    unit_cnt = 0
    for key in ("p1_units", "p2_units", "p1_natural_units", "p2_natural_units"):
        for entry in case.get(key) or ():
            if isinstance(entry, (list, tuple)) and len(entry) >= 2 and isinstance(entry[1], int):
                unit_cnt += entry[1]
            elif isinstance(entry, dict) and isinstance(entry.get("count"), int):
                unit_cnt += entry["count"]
    return (-max_loops, -unit_cnt, job_idx, str(case.get("id", "")))


def _job_namespace(raw_job, defaults, jobs):
    merged = dict(defaults)
    merged.update(raw_job)
    for req in ("arena", "cases", "output", "maps_dir"):
        if not merged.get(req):
            raise ValueError(f"batch job missing required field '{req}'")
    ns = argparse.Namespace(
        arena=Path(merged["arena"]).resolve(),
        cases=Path(merged["cases"]).resolve(),
        output=Path(merged["output"]).absolute(),
        repo_dir=Path(merged.get("repo_dir", REPO)).resolve(),
        runner=Path(merged.get("runner", REPO / "tools" / "sc2-tactics-arena.py")).resolve(),
        maps_dir=Path(merged["maps_dir"]).resolve(),
        map=str(merged.get("map", DEFAULT_MAP)),
        mode=str(merged.get("mode", "fixed")),
        rival_arena=Path(merged["rival_arena"]).resolve() if merged.get("rival_arena") else None,
        profile_suffix=str(merged.get("profile_suffix", "")),
        rival_profile_suffix=str(merged.get("rival_profile_suffix", "")),
        p1_policy=merged.get("p1_policy"),
        p2_policy=merged.get("p2_policy"),
        pro_weights=Path(merged["pro_weights"]).resolve() if merged.get("pro_weights") else None,
        p1_pro_weights=Path(merged["p1_pro_weights"]).resolve() if merged.get("p1_pro_weights") else None,
        p2_pro_weights=Path(merged["p2_pro_weights"]).resolve() if merged.get("p2_pro_weights") else None,
        p1_temperature=merged.get("p1_temperature"),
        p2_temperature=merged.get("p2_temperature"),
        p1_pro_seed=merged.get("p1_pro_seed"),
        p2_pro_seed=merged.get("p2_pro_seed"),
        log_pro_trajectories=bool(merged.get("log_pro_trajectories", False)),
        jobs=jobs,
        two_base_release_loop=merged.get("two_base_release_loop"),
        seed=merged.get("seed"),
        name=list(merged.get("name") or []),
        start_from=Path(merged["start_from"]).resolve() if merged.get("start_from") else None,
        dry_run=False,
    )
    _validate_run_args(ns)
    return ns


def run_batch(args):
    """Run multiple suite/arm duel jobs through one flat LPT worker pool.

    Preserves identical per-job output directories and per-job summary.jsonl files
    while eliminating inter-suite/inter-arm serial tail barriers.
    """
    if args.jobs < 1:
        raise ValueError("--jobs must be positive")
    raw = read_json(args.manifest)
    if isinstance(raw, list):
        defaults = {}
        raw_jobs = raw
    elif isinstance(raw, dict) and isinstance(raw.get("jobs"), list):
        defaults = dict(raw.get("defaults") or {})
        raw_jobs = raw["jobs"]
    else:
        raise ValueError("batch manifest must be a JSON list of jobs or {'defaults': ..., 'jobs': [...]}")
    if not raw_jobs:
        raise ValueError("batch manifest contains no jobs")

    job_specs = []
    seen_outputs = set()
    flat_items = []
    for job_idx, raw_job in enumerate(raw_jobs):
        ns = _job_namespace(raw_job, defaults, args.jobs)
        if ns.output in seen_outputs:
            raise ValueError(f"duplicate output directory in batch manifest: {ns.output}")
        seen_outputs.add(ns.output)
        own = load_roster(ns.arena)
        rivals = load_roster(ns.rival_arena) if ns.rival_arena is not None else {}
        plans = [
            prepare_case(ns, case, own, rivals)
            for case in select_cases(ns.cases, ns.name)
        ]
        job_specs.append((job_idx, ns))
        for plan in plans:
            flat_items.append((job_idx, plan))

    flat_items.sort(key=lambda item: _case_lpt_key(item[0], item[1]))
    if args.dry_run:
        for job_idx, (path, case, start, command) in flat_items:
            print(
                json.dumps(
                    {
                        "job_index": job_idx,
                        "output": str(path),
                        "case": case["id"],
                        "start": start,
                        "command": command,
                    }
                )
            )
        return 0

    summary_streams = {}
    try:
        for job_idx, ns in job_specs:
            ns.output.mkdir(parents=True, exist_ok=False)
            summary_streams[job_idx] = (ns.output / "summary.jsonl").open("x")
        failed = False
        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            futures = {
                pool.submit(run_case, plan): job_idx for job_idx, plan in flat_items
            }
            for future in as_completed(futures):
                job_idx = futures[future]
                report = future.result()
                failed |= report["status"] == "failed"
                line = json.dumps(report)
                print(line, file=summary_streams[job_idx], flush=True)
                print(line, flush=True)
        return int(failed)
    finally:
        for stream in summary_streams.values():
            stream.close()


def run(args):
    _validate_run_args(args)
    own = load_roster(args.arena)
    rivals = load_roster(args.rival_arena) if args.rival_arena is not None else {}
    plans = [
        prepare_case(args, case, own, rivals)
        for case in select_cases(args.cases, args.name)
    ]
    if args.dry_run:
        for path, case, start, command in plans:
            print(
                json.dumps(
                    {
                        "output": str(path),
                        "case": case["id"],
                        "start": start,
                        "command": command,
                    }
                )
            )
        return 0
    args.output.mkdir(parents=True, exist_ok=False)
    with (
        ThreadPoolExecutor(args.jobs) as pool,
        (args.output / "summary.jsonl").open("x") as output,
    ):
        failed = False
        for report in pool.map(run_case, plans):
            failed |= report["status"] == "failed"
            print(json.dumps(report), file=output, flush=True)
            print(json.dumps(report), flush=True)
    return int(failed)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="task", required=True)
    staging = sub.add_parser(
        "stage", help="stage a native matchplay variant using existing profiles"
    )
    for key in ("arena", "binary", "output"):
        staging.add_argument(key, type=Path)
    launching = sub.add_parser("run", help="run one captured arena duel per case")
    for key in ("arena", "cases", "output"):
        launching.add_argument(key, type=Path)
    launching.add_argument("--repo-dir", type=Path, default=REPO)
    launching.add_argument(
        "--runner", type=Path, default=REPO / "tools" / "sc2-tactics-arena.py"
    )
    launching.add_argument("--maps-dir", type=Path, required=True)
    launching.add_argument("--map", default=DEFAULT_MAP)
    launching.add_argument("--mode", choices=("fixed", "live"), default="fixed")
    launching.add_argument("--rival-arena", type=Path)
    launching.add_argument("--profile-suffix", default="", choices=("", "R"))
    launching.add_argument("--rival-profile-suffix", default="", choices=("", "R"))
    launching.add_argument("--p1-policy", choices=POLICY_CHOICES, default=None)
    launching.add_argument("--p2-policy", choices=POLICY_CHOICES, default=None)
    launching.add_argument("--pro-weights", type=Path, default=None)
    launching.add_argument("--p1-pro-weights", type=Path, default=None)
    launching.add_argument("--p2-pro-weights", type=Path, default=None)
    launching.add_argument("--p1-temperature", type=float, default=None)
    launching.add_argument("--p2-temperature", type=float, default=None)
    launching.add_argument("--p1-pro-seed", type=int, default=None)
    launching.add_argument("--p2-pro-seed", type=int, default=None)
    launching.add_argument(
        "--log-pro-trajectories",
        action="store_true",
        default=False,
        help="Opt-in live policy trajectory logging (saves p1_pro_traj.jsonl and p2_pro_traj.jsonl per case)",
    )
    launching.add_argument("--jobs", type=int, default=1)
    launching.add_argument(
        "--two-base-release-loop",
        type=int,
        help="Require a fixed two-base release tick for every case",
    )
    launching.add_argument(
        "--seed", type=int, help="override each case's replay-derived seed"
    )
    launching.add_argument(
        "--name",
        action="append",
        default=[],
        help="case ID glob, repeat to select more",
    )
    launching.add_argument(
        "--start-from",
        type=Path,
        help="earlier run matching each case's start_from_id or its own ID",
    )
    launching.add_argument(
        "--dry-run",
        action="store_true",
        help="validate and print commands without writing or running",
    )
    batching = sub.add_parser(
        "batch",
        help="run multiple suite/arm duel jobs through one flat LPT worker pool",
    )
    batching.add_argument("manifest", type=Path)
    batching.add_argument("--jobs", type=int, default=1)
    batching.add_argument(
        "--dry-run",
        action="store_true",
        help="validate and print LPT-ordered commands without writing or running",
    )
    args = parser.parse_args(argv)
    try:
        if args.task == "stage":
            stage(args.arena.resolve(), args.binary.resolve(), args.output.absolute())
            return 0
        if args.task == "batch":
            args.manifest = args.manifest.resolve()
            return run_batch(args)
        for key in (
            "arena",
            "cases",
            "runner",
            "repo_dir",
            "maps_dir",
            "rival_arena",
            "start_from",
            "pro_weights",
            "p1_pro_weights",
            "p2_pro_weights",
        ):
            if getattr(args, key) is not None:
                setattr(args, key, getattr(args, key).resolve())
        args.output = args.output.absolute()
        return run(args)
    except (KeyError, OSError, TypeError, ValueError) as error:
        parser.exit(2, f"micro duels: {error}\n")


if __name__ == "__main__":
    raise SystemExit(main())
