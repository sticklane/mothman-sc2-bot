"""Rotate a frozen SC2 roster through both slots. Run with private arena copies."""

import argparse
import concurrent.futures
import hashlib
import json
import subprocess
import sys
from pathlib import Path


def fixtures(roster, scenarios, *, cycle=0, maps=None):
    """One seeded live game per drill. Rotate both sides across cycles."""
    names = [b["name"] for b in roster]
    if len(names) != len(set(names)) or any(
        not n or n in (".", "..", "MicroDummy", "rotate") or Path(n).name != n
        for n in names
    ):
        raise ValueError("Invalid roster")
    roles = {
        r: sorted(b["name"] for b in roster if b["race"] in (r, "R")) for r in "PTZ"
    }
    seen = set()
    for case in scenarios:
        sid = case["id"]
        if sid in seen:
            raise ValueError(f"Duplicate drill {sid}")
        seen.add(sid)
        group = case.get("start_like") or sid
        token = hashlib.sha256(group.encode()).digest()
        code = hashlib.sha256(sid.encode()).hexdigest()[:16]
        left, right = [roles[case[field][0]] for field in ("our_race", "enemy_race")]
        if not left or not right:
            raise ValueError(f"Missing live roster for {sid}")
        first = left[(int.from_bytes(token[:4], "big") + cycle) % len(left)]
        others = [bot for bot in right if bot != first]
        if not others:
            raise ValueError(f"No distinct live rival for {sid}")
        second = others[(int.from_bytes(token[4:8], "big") + cycle) % len(others)]
        yield {
            "case": sid,
            "seed": int.from_bytes(token[8:12], "big") or 1,
            "first": first,
            "second": second,
            "code": code,
            "map": (maps or {}).get(sid, case.get("map") or "AcropolisAIE.SC2Map"),
        }


def validate_plan(plan, roster, scenarios):
    players = {b["name"]: b["race"] for b in roster}
    cases = {s["id"]: s for s in scenarios}
    for fixture in plan:
        case = cases.get(fixture["case"])
        if not case or fixture["first"] == fixture["second"]:
            raise ValueError("Each fixture needs a known scenario and distinct players")
        for side, race in (("first", "our_race"), ("second", "enemy_race")):
            name = fixture[side]
            if (
                name in ("MicroDummy", "rotate", ".", "..")
                or not name
                or Path(name).name != name
                or players.get(name) not in (case[race][0], "R")
            ):
                raise ValueError(f"Invalid live player for {fixture['case']} {side}")
        if type(fixture["seed"]) is not int or fixture["seed"] < 1:
            raise ValueError("A duel requires a positive seed")


def play(item):
    root = args.out / item["code"]
    root.mkdir(exist_ok=True)
    status = root / "status.json"
    if status.exists():
        return json.loads(status.read_text())
    report = root / "arena.json"
    # Retain the front layouts and source identities alongside each receipt so
    # drill_decision_audit can attribute orders to the actual starting armies.
    case = scenarios[item["case"]]
    origin = [scenarios[case["start_like"]]] if case.get("start_like") else []
    (root / "case.json").write_text(
        json.dumps({"schema_version": 3, "scenarios": origin + [case]})
    )
    cmd = [
        sys.executable,
        "-B",
        str(args.runner),
        "--repo-dir",
        str(args.snapshot),
        "--arena-dir",
        str(args.arena),
        "--maps-dir",
        str(args.maps),
        "--mode",
        "duel",
        "--opponent",
        "self",
        "--suite",
        "all",
        "--race",
        "all",
        "--step-size",
        "4",
        "--duel-seed",
        str(item["seed"]),
        "--workers",
        "1",
        "--scenarios",
        str(args.catalog),
        "--scenario-ids",
        item["case"],
        "--out",
        str(report),
        "--save-replays-dir",
        str(root / "replays"),
        "--map",
        item.get("map", "AcropolisAIE.SC2Map"),
        "--challenger",
        item["first"],
        "--rival",
        item["second"],
    ]
    row = dict(item, state="error")
    with (root / "runner.log").open("w") as f:
        result = subprocess.run(cmd, stdout=f, stderr=subprocess.STDOUT, check=False)
    row["exit"] = result.returncode
    if result.returncode == 0 and report.exists():
        games = json.loads(report.read_text())["scenarios"]
        if len(games) == 1:
            g = games[0]
            if (g["p1_bot"], g["p2_bot"], g["id"], g["opponent_mode"]) != (
                item["first"],
                item["second"],
                item["case"],
                "self",
            ):
                raise ValueError("Wrong controllers or game")
            replay, = (root / "replays").glob("*.SC2Replay")
            row.update(
                state="recorded",
                replay=str(replay.resolve()),
                reason=g["end_reason"],
                outcome=g["winner"],
                start=g["start_loop"],
                end=g["end_loop"],
            )
    status.with_suffix(".tmp").write_text(json.dumps(row))
    status.with_suffix(".tmp").replace(status)
    print(item["code"], row["state"], flush=True)
    return row


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    for k in ["arena", "maps", "snapshot", "runner", "catalog", "out"]:
        p.add_argument("--" + k, type=Path, required=True)
    p.add_argument("--workers", type=int, default=4)
    p.add_argument("--plan", type=Path)
    p.add_argument("--cycle", type=int, default=0)
    args = p.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    roster = args.arena / "bots" / "roster.json"
    catalog = json.loads(args.catalog.read_text())
    plan = (
        json.loads(args.plan.read_text())
        if args.plan
        else list(
            fixtures(
                json.loads(roster.read_text()),
                catalog["scenarios"],
                cycle=args.cycle,
                maps=catalog.get("maps"),
            )
        )
    )
    validate_plan(plan, json.loads(roster.read_text()), catalog["scenarios"])
    scenarios = {s["id"]: s for s in catalog["scenarios"]}
    for field in ("case", "code"):
        values = [r[field] for r in plan]
        if field == "code" and len(values) != len(set(values)):
            raise ValueError("Duplicate trial folder")
        if any(not v or Path(v).name != v or v in (".", "..") for v in values):
            raise ValueError("Invalid trial identifier")
    levels = {r.get("map", "AcropolisAIE.SC2Map") for r in plan}
    if any(Path(m).name != m or not m.endswith(".SC2Map") for m in levels):
        raise ValueError("Invalid map")
    manifest = args.out / "manifest.json"
    body = json.dumps(
        {
            "plan": plan,
            "inputs": {
                str(f): hashlib.sha256(f.read_bytes()).hexdigest()
                for f in [
                    roster,
                    args.runner,
                    args.catalog,
                    args.snapshot / "identity.json",
                    *[args.maps / m for m in sorted(levels)],
                    Path(__file__),
                ]
            },
        },
        sort_keys=True,
    )
    if manifest.exists() and manifest.read_text() != body:
        raise ValueError("Inputs changed. Use a fresh directory.")
    manifest.write_text(body)
    with concurrent.futures.ThreadPoolExecutor(args.workers) as pool:
        outcomes = list(pool.map(play, plan))
    print(sum(r["state"] == "recorded" for r in outcomes), "/", len(plan))
