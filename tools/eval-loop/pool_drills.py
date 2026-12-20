"""Reproduce first-Zealot decisions on mirrored Acropolis openings."""

import argparse
import json
import math
import subprocess
import sys
from pathlib import Path


def cases(angle, post="gap"):
    """Hold the wall constant and vary only the wave size and approach."""
    for side, sign, start in (
        ("south", 1, [142.5, 33.5]),
        ("north", -1, [33.5, 138.5]),
    ):
        wall = [
            ("pylon", 0, 0),
            ("gateway", -0.5, 4.5),
            ("gateway", 5.5, -0.5),
            ("cybernetics-core", -4.5, -0.5),
            ("pylon", 4, 4),
            ("zealot", 1, 2) if post == "gap" else ("zealot", 1.5, -1),
            ("probe", 8, 4),
        ]
        for count in (4, 6):
            yield (
                start,
                {
                    "id": f"pool-{side}-{count}",
                    "our_race": "Protoss",
                    "enemy_race": "Zerg",
                    "category": "early-rush-defense",
                    "tier": "canonical",
                    "description": "Hold the first Pylon against a flank",
                    "max_loops": 352,
                    "terrain": "open",
                    "use_main_base": False,
                    "allow_macro": True,
                    "p1_units": [[kind, 1, x * sign, y * sign] for kind, x, y in wall],
                    "p2_units": [
                        [
                            "zergling",
                            count,
                            -8 * sign,
                            (-3 if angle == "flank" else 3) * sign,
                        ]
                    ],
                },
            )


def prepare(dest, angle, post="gap"):
    starts, rows = {}, []
    for start, case in cases(angle, post):
        starts[case["id"]] = start
        rows.append(case)
    dest.mkdir(parents=True, exist_ok=True)
    (dest / "starts.json").write_text(json.dumps(starts))
    (dest / "cases.json").write_text(
        json.dumps({"schema_version": 3, "scenarios": rows})
    )


def measure(row, start, case):
    def check(ok, reason):
        if not ok:
            raise ValueError(f"{case['id']}: {reason}")

    check(
        row["p1_start_xy"] == start
        and row["allow_macro"]
        and row["race"] == "Protoss"
        and row["enemy_race"] == "Zerg"
        and row["opponent_mode"] == "dummy",
        "wrong start, races or mode",
    )
    shots = row["fight_snapshots"]
    before, after = shots["start"], shots["end"]
    # A fully visible wave can verify the start. Always require the owner's
    # observation for casualties, since missing enemies can just be in fog.
    visible = before["p2_source"] == "visible" and shots["flags"] == ["p2_missing"]
    check(
        (not shots["flags"] or visible)
        and after["loop"] - before["loop"] == 180
        and 0 <= before["loop"] - row["start_loop"] <= 4
        and all(
            s["p2_source"] == "owner" and abs(s["p2_loop"] - s["loop"]) <= 4
            for s in ([after] if visible else [before, after])
        ),
        "incomplete or misaligned snapshots",
    )
    center = row["arena_cx"], row["arena_cy"]

    def distance(unit, x=0, y=0):
        return math.hypot(unit["x"] - center[0] - x, unit["y"] - center[1] - y)

    # SC2 spreads a pack around its spawn. Buildings must be on the exact tiles.
    for team in ("p1", "p2"):
        units = list(before[team])
        for kind, count, x, y in case[team + "_units"]:
            tolerance = {"zealot": 0.5, "probe": 0.5, "zergling": 2}.get(kind, 0)
            group = [
                u for u in units if u["type"] == kind and distance(u, x, y) <= tolerance
            ]
            check(len(group) == count, f"wrong {kind} count or placement")
            for u in group:
                check(
                    u["hp"] == u["hp_max"] and u["shield"] == u["shield_max"],
                    f"damaged {kind} at start",
                )
                units.remove(u)
        check(not units, f"unexpected {team} units")

    def vitality(unit):
        return unit["hp"] + unit["shield"]

    post = next(u for u in before["p1"] if u["type"] == "pylon" and distance(u) == 0)
    zealot = next(u for u in before["p1"] if u["type"] == "zealot")
    allies = {u["tag"]: u for u in after["p1"]}
    defender = allies.get(zealot["tag"])
    buildings = [u for u in before["p1"] if u["type"] not in ("zealot", "probe")]
    damage = {
        u["tag"]: vitality(u)
        - (vitality(allies[u["tag"]]) if u["tag"] in allies else 0)
        for u in buildings
    }
    orders = [
        s
        for s in row["p1_order_samples"]
        if s["first_tag"] == zealot["tag"] and s["result"] == 1
    ]
    first = min(orders, key=lambda s: s["loop"], default={}).get("ability")
    retreat = next(
        (
            e["frame"] - row["start_loop"]
            for e in row["p1_squad_events"]
            if e.get("state") == "retreat"
            and any(a["tag"] == zealot["tag"] for a in e["ally"])
        ),
        None,
    )
    return {
        "wave_source": before["p2_source"],
        "first_sampled_ability": first,
        "retreat_loop": retreat,
        "zealot_hp_shield": vitality(defender) if defender else 0,
        "tiles_from_pylon": round(distance(defender), 1) if defender else None,
        "first_pylon_damage": damage[post["tag"]],
        "building_damage": sum(damage.values()),
        "zerglings_alive": len(after["p2"]),
        "zergling_hp": round(sum(map(vitality, after["p2"])), 1),
        "final_probes": row["p1_end_types"].get("probe", 0),
        "final_zealot": row["p1_end_types"].get("zealot", 0),
        "final_lings": row["p2_end_types"].get("zergling", 0),
        "winner": row["winner"],
    }


def review(runs, angle, post="gap"):
    results = {}
    expected = list(cases(angle, post))
    reference = {}
    for label, run in runs.items():
        if (run["map"], run["mode"], run["opponent_mode"]) != (
            "AcropolisAIE.SC2Map",
            "duel",
            "dummy",
        ):
            raise ValueError(f"{label}: unexpected map or mode")
        rows = {row["id"]: row for row in run["scenarios"]}
        if len(run["scenarios"]) != len(expected) or set(rows) != {
            c["id"] for _, c in expected
        }:
            raise ValueError(f"{label}: missing, duplicate or extra cases")
        for start, case in expected:
            key = case["id"]
            row = rows[key]
            setup = (
                run["engine"],
                row["duel_seed"],
                row["arena_cx"],
                row["arena_cy"],
                row["p1_bot"],
                row["p2_bot"],
                row["applied_p1_upgrade_ids"],
                row["applied_p2_upgrade_ids"],
            )
            if setup != reference.setdefault(key, setup):
                raise ValueError(f"{label}: {key} changed setup")
            results.setdefault(key, {})[label] = dict(
                build=run["rev_id"], **measure(row, start, case)
            )
    return results


def run_batch(args):
    dest = args.directory.resolve()
    arena = args.arena.resolve()
    runner = Path(__file__).resolve().parents[1] / "sc2-tactics-arena.py"
    dest.mkdir(parents=True, exist_ok=False)
    prepare(dest, args.angle, args.post)
    output = dest / "result.json"
    command = [
        sys.executable,
        "-B",
        runner,
        "--repo-dir",
        args.snapshot.resolve(),
        "--arena-dir",
        arena,
        "--maps-dir",
        arena / "maps",
        "--mode",
        "duel",
        "--opponent",
        "dummy",
        "--suite",
        "all",
        "--race",
        "all",
        "--map",
        "AcropolisAIE.SC2Map",
        "--step-size",
        "4",
        "--duel-seed",
        "1953",
        "--workers",
        "2",
        "--scenarios",
        dest / "cases.json",
        "--start-file",
        dest / "starts.json",
        "--out",
        output,
        "--stream-jsonl",
        dest / "results.jsonl",
        "--save-replays-dir",
        dest / "replays",
    ]
    log = dest / "runner.log"
    with log.open("w") as stream:
        result = subprocess.run(
            command, check=False, stdout=stream, stderr=subprocess.STDOUT
        )
    if result.returncode:
        raise ValueError(f"arena failed, see {log}")
    data = review({str(output): json.loads(output.read_text())}, args.angle, args.post)
    (dest / "review.json").write_text(json.dumps(data, indent=2))
    for key, row in data.items():
        r = row[str(output)]
        print(
            key,
            "retreat loop",
            r["retreat_loop"],
            "building damage",
            r["building_damage"],
            "Zealot HP + shields",
            r["zealot_hp_shield"],
            "lings alive",
            r["zerglings_alive"],
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--angle", choices=("front", "flank"), default="flank")
    parser.add_argument("--post", choices=("gap", "corner"), default="gap")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("prepare").add_argument("directory", type=Path)
    commands.add_parser("review").add_argument("outputs", nargs="+", type=Path)
    run = commands.add_parser("run")
    run.add_argument("snapshot", type=Path)
    run.add_argument("directory", type=Path)
    run.add_argument("--arena", type=Path, default=Path.home() / "sc2-local-arena")
    args = parser.parse_args()
    if args.command == "prepare":
        prepare(args.directory, args.angle, args.post)
        return
    try:
        if args.command == "run":
            run_batch(args)
            return
        runs = {str(p): json.loads(p.read_text()) for p in args.outputs}
        if len(runs) != len(args.outputs):
            raise ValueError("duplicate input")
        print(json.dumps(review(runs, args.angle, args.post), indent=2))
    except (KeyError, ValueError, OSError, TypeError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
