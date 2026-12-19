"""Export one row per local fight from an isolated concurrent arena run."""

import argparse
import csv
import json
from collections import Counter
from pathlib import Path


def summarize(catalog, games):
    plan = {row["id"]: row for row in catalog}
    if Counter(game["id"] for game in games) != Counter(plan.keys()) or len(
        plan
    ) != len(catalog):
        raise ValueError("missing, duplicate or unplanned exercises")
    for game in games:
        sid = game["id"]
        spec = plan[sid]
        if game["end_reason"] not in {
            "all_fights_resolved",
            "economy_window_complete",
            "max_loops",
            "no_damage_stalemate",
        }:
            raise ValueError(f"{sid} incomplete exercise")
        if (
            game["allow_macro"] != spec["allow_macro"]
            or game["opponent_mode"] != "dummy"
        ):
            raise ValueError(f"{sid} changed macro or opponent settings")
        report = game["concurrent"]
        fronts = report["fights"]
        if not report["valid"] or len(fronts) != len(spec["fights"]):
            raise ValueError(f"{sid} invalid run {report['errors']}")
        for i, (front, planned) in enumerate(zip(fronts, spec["fights"]), 1):
            src = front["source"]
            if src != planned["source"]:
                raise ValueError(f"{sid} source changed at site {i}")

            def army(key, planned=planned):
                return ", ".join(f"{n} {name}" for name, n, *_ in planned[key])

            yield {
                "exercise": sid,
                "site": i,
                "simultaneous_damage": report["peak_damage_fronts_22_loops"],
                "total_sites": len(fronts),
                "result": front["result"],
                "reason": front.get("reason", "unresolved"),
                "ours": army("p1_units"),
                "opponent": army("p2_units"),
                "survivors": front["ours_alive"],
                "enemy_survivors": front["enemy_alive"],
                "first_damage": front["first_damage"],
                "last_damage": front["last_damage"],
                "first_local_order": front["first_local_order"],
                "local_orders": front["local_orders"],
                "shared_orders": front["shared_orders"],
                "orders": front["orders"],
                "end_loop": front.get("end_loop"),
                "source_replay": src["key"],
                "pro_side": src["side"],
                "players": " vs ".join(src["players"]),
                "patch": src["patch"],
                "pro_map": src["map"],
                "sample_loop": src["loop"],
                "loss_loop": src["loss_loop"],
                "pro_xy": src["xy"],
                "arena_xy": front["site"],
                "seed": game.get("duel_seed"),
                "start": game.get("p1_start_xy"),
            }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("catalog", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("reports", nargs="+", type=Path)
    args = parser.parse_args()
    games = [s for p in args.reports for s in json.loads(p.read_text())["scenarios"]]
    rows = list(summarize(json.loads(args.catalog.read_text())["scenarios"], games))
    with args.output.open("w", newline="") as dst:
        writer = csv.DictWriter(dst, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)
    for n in sorted({r["total_sites"] for r in rows}):
        local = [r for r in rows if r["total_sites"] == n]
        peak = sum(r["site"] == 1 and r["simultaneous_damage"] == n for r in local)
        print(
            n,
            "sites,",
            peak,
            "of",
            len(local) // n,
            "with damage at every site within 22 loops,",
            dict(
                Counter(
                    r["result"] if r["result"] != "loss" else r["reason"] for r in local
                )
            ),
        )
    for game in games:
        if game["concurrent"]["macro"]:
            print(game["id"], game["p1_start_xy"], game["concurrent"]["macro"])
