"""Run one independent SC2 duel per race-compatible bot and drill, resumably."""

import argparse
import concurrent.futures
import hashlib
import json
import subprocess
import sys
import time
from pathlib import Path

RUNNER = Path(__file__).resolve().parents[1] / "sc2-tactics-arena.py"
BASE = "Mothman"


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write(path, data):
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(data, sort_keys=True) + "\n")
    temp.replace(path)


def load(path):
    return json.loads(path.read_text())


def fixtures(catalog, roster):
    names = [b["name"] for b in roster]
    if (
        len(set(names)) != len(names)
        or any(not n or Path(n).name != n or n in ("..", BASE) for n in names)
        or any(b["race"] not in ("P", "T", "Z", "R") for b in roster)
    ):
        raise ValueError("Invalid roster")
    seen = set()
    for row in catalog["scenarios"]:
        key = row["id"]
        if key in seen or row["our_race"] not in ("Protoss", "Terran", "Zerg"):
            raise ValueError(key)
        seen.add(key)
        field = catalog.get("maps", {}).get(key, "AcropolisAIE.SC2Map")
        if Path(field).name != field or not field.endswith(".SC2Map"):
            raise ValueError(field)
        code = hashlib.sha256(key.encode()).hexdigest()
        bots = [b["name"] for b in roster if b["race"] in ("R", row["our_race"][0])]
        yield {
            "id": key,
            "case": code[:16],
            "seed": int(code[:7], 16),
            "map": field,
            "bots": [BASE, *bots],
            "race": row["our_race"],
        }


def run(args, fixture, bot):
    root = args.out / fixture["case"]
    directory = root / bot
    directory.mkdir(parents=True, exist_ok=True)
    status = directory / "status.json"
    if status.is_file():
        return load(status)
    started = time.time()
    cmd = [
        sys.executable,
        "-B",
        str(RUNNER),
        "--repo-dir",
        str(args.snapshot),
        "--arena-dir",
        str(args.arena),
        "--maps-dir",
        str(args.maps),
        "--mode",
        "duel",
        "--opponent",
        "dummy",
        "--suite",
        "all",
        "--race",
        "all",
        "--step-size",
        "4",
        "--duel-seed",
        str(fixture["seed"]),
        "--workers",
        "1",
        "--scenarios",
        str(root / "case.json"),
        "--scenario-ids",
        fixture["id"],
        "--out",
        str(directory / "arena.json"),
        "--save-replays-dir",
        str(directory / "replays"),
        "--map",
        fixture["map"],
    ]
    if bot != BASE:
        cmd += ["--challenger", bot]
        if (root / "starts.json").is_file():
            cmd += ["--start-file", str(root / "starts.json")]
    result = {"id": fixture["id"], "bot": bot, "started": started, "state": "error"}
    with (directory / "runner.log").open("w") as log:
        proc = subprocess.run(cmd, stdout=log, stderr=subprocess.STDOUT, check=False)
    result["exit"] = proc.returncode
    if not proc.returncode:
        rows = load(directory / "arena.json")["scenarios"]
        result["state"] = "missing"
        if len(rows) == 1 and rows[0]["id"] == fixture["id"]:
            row = rows[0]
            if row.get("challenger", BASE) != bot:
                raise ValueError("Unexpected controller")
            result.update(
                state="played", reason=row.get("end_reason"), winner=row.get("winner")
            )
            if bot == BASE and row.get("p1_start_xy"):
                write(root / "starts.json", {fixture["id"]: row["p1_start_xy"]})
    result["finished"] = time.time()
    write(status, result)
    print(json.dumps(result), flush=True)
    return result


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("snapshot", "arena", "maps", "catalog", "out"):
        p.add_argument("--" + name, type=Path, required=True)
    p.add_argument("--workers", type=int, default=6)
    args = p.parse_args()
    if not 1 <= args.workers <= 32:
        p.error("workers must be between 1 and 32")
    roster = args.arena / "bots" / "roster.json"
    catalog = load(args.catalog)
    plan = list(fixtures(catalog, load(roster)))
    args.out.mkdir(parents=True, exist_ok=True)
    manifest = args.out / "plan.json"
    data = {
        "runner": digest(RUNNER),
        "catalog": digest(args.catalog),
        "snapshot": digest(args.snapshot / "identity.json"),
        "roster": digest(roster),
        "fixtures": plan,
    }
    if manifest.exists() and load(manifest) != data:
        p.error("Use a separate output directory for changed inputs")
    write(manifest, data)
    # Start several references ahead, then interleave the bots by scenario.
    with concurrent.futures.ThreadPoolExecutor(args.workers) as pool:
        futures = {}
        for item, row in zip(plan, catalog["scenarios"], strict=True):
            root = args.out / item["case"]
            root.mkdir(exist_ok=True)
            write(root / "case.json", {"scenarios": [row]})
        width = max(args.workers, 3)
        for start in range(0, len(plan), width):
            block = plan[start : start + width]
            for item in block:
                futures[item["id"]] = pool.submit(run, args, item, BASE)
            for item in block:
                futures[item["id"]].result()
                for bot in item["bots"][1:]:
                    pool.submit(run_checked, args, item, bot)
            # Keep bounded backlog. Jobs write their own atomic status records.
        # All queued jobs finish before leaving the executor.
    missing = sum(
        not (args.out / item["case"] / bot / "status.json").exists()
        for item in plan
        for bot in item["bots"]
    )
    if missing:
        raise SystemExit(f"{missing} jobs missing, resume this run")


def run_checked(*args):
    try:
        run(*args)
    except (OSError, ValueError, KeyError) as exc:
        print(args[-1], args[-2]["id"], repr(exc), file=sys.stderr, flush=True)


if __name__ == "__main__":
    main()
