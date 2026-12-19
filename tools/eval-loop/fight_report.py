"""Export one row per local fight from an isolated concurrent arena run."""

import argparse
import csv
import json
from collections import Counter
from pathlib import Path

RAID_FIELDS = (
    "mining_start",
    "original_workers_end",
    "original_mining_end",
    "first_worker_missing",
    "workers_end",
    "mining_end",
    "mined",
)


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

            raid = src.get("objective") == "protect_workers"
            macro = report.get("macro", {}) if raid else {}
            if raid and (
                macro.get("mining_start") != 8
                or game["end_loop"] - game["start_loop"] != spec["max_loops"]
                or game["end_reason"] != "economy_window_complete"
                or any(
                    macro.get(k) is None
                    for k in RAID_FIELDS
                    if k != "first_worker_missing"
                )
            ):
                raise ValueError(f"{sid} missing worker defense measurements")
            yield {
                "objective": src.get("objective", "hold"),
                **{k: macro.get(k) for k in RAID_FIELDS},
                "exercise": sid,
                "site": i,
                "simultaneous_damage": report["peak_damage_fronts_22_loops"],
                "total_sites": len(fronts),
                "result": front["result"],
                "reason": front.get("reason", "unresolved"),
                "ours": ", ".join(
                    filter(None, ["8 workers" if raid else "", army("p1_units")])
                ),
                "opponent": army("p2_units"),
                "our_value_lost": front["ours_lost"],
                "enemy_value_lost": front["enemy_lost"],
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
                "year": src["year"],
                "patch": src["patch"],
                "pro_victim": src.get("victim"),
                "pro_killer": src.get("killer"),
                "pro_hall_xy": src.get("hall_xy"),
                "pro_map": src["map"],
                "sample_loop": src["loop"],
                "loss_loop": src["loss_loop"],
                "pro_xy": src["xy"],
                "arena_xy": front["site"],
                "seed": game.get("duel_seed"),
                "start": game.get("p1_start_xy"),
                "start_loop": game.get("start_loop"),
                "arena_map": game.get("effective_map"),
            }


def load_games(paths):
    games = []
    for path in paths:
        doc = json.loads(path.read_text())
        for s in doc["scenarios"]:
            games.append(
                {
                    **s,
                    "engine": doc.get("engine"),
                    "revision": doc.get("rev_id"),
                    "effective_map": s.get("effective_map") or doc.get("map"),
                }
            )
    return games


def mismatch(left, right):
    """Reject the whole exercise if even one group started differently."""
    for field in (
        "engine",
        "effective_map",
        "duel_seed",
        "p1_start_xy",
        "start_loop",
        "race",
        "enemy_race",
        "applied_p1_upgrade_ids",
        "applied_p2_upgrade_ids",
    ):
        if left.get(field) is None or left[field] != right.get(field):
            return field
    if not left["duel_seed"] or not left["p1_start_xy"]:
        return "missing seed or spawn"
    for a, b in zip(
        left["concurrent"]["fights"], right["concurrent"]["fights"], strict=True
    ):
        if (
            not a.get("positions")
            or a["positions"] != b.get("positions")
            or a["site"] != b["site"]
        ):
            return "combat positions"
    return ""


def compare(catalog, baseline, candidate, *, alone=False):
    for arm in (baseline, candidate):
        revisions = {s.get("revision") for s in arm}
        if len(revisions) != 1 or not all(revisions):
            raise ValueError("each arm requires one identified revision")
    if alone:
        from mine_fights import isolated_raid

        if baseline[0]["revision"] != candidate[0]["revision"]:
            raise ValueError("isolated raids require the same bot revision")
        plan = [isolated_raid(s) for s in catalog]
        names = {single["id"]: full["id"] for single, full in zip(plan, catalog)}
    else:
        plan = catalog
        names = {s["id"]: s["id"] for s in catalog}
    old = {(names[r["exercise"]], r["site"]): r for r in summarize(plan, baseline)}
    rows = list(summarize(catalog, candidate))
    controls = {names[g["id"]]: g for g in baseline}
    trials = {g["id"]: g for g in candidate}
    rejected = {}
    for sid, game in trials.items():
        if alone:
            # The intervention is the extra battle. Only the home start must match.
            report = game["concurrent"]
            game = {**game, "concurrent": {**report, "fights": report["fights"][:1]}}
        rejected[sid] = mismatch(controls[sid], game)
    for row in rows:
        sid = row["exercise"]
        if alone and row["site"] != 1:
            continue
        prior = old[sid, row["site"]]
        yield {
            **row,
            "comparison": "alone vs concurrent" if alone else "baseline vs candidate",
            "baseline": controls[sid]["revision"],
            "candidate": trials[sid]["revision"],
            "excluded": rejected[sid],
            **{f"prior_{k}": prior[k] for k in RAID_FIELDS},
            "prior_result": prior["result"],
            "prior_reason": prior["reason"],
            "prior_our_value_lost": prior["our_value_lost"],
            "prior_enemy_value_lost": prior["enemy_value_lost"],
            "prior_shared_orders": prior["shared_orders"],
            "prior_local_orders": prior["local_orders"],
            "win_delta": None
            if rejected[sid]
            else int(row["result"] == "win") - int(prior["result"] == "win"),
        }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("catalog", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("reports", nargs="+", type=Path)
    choice = parser.add_mutually_exclusive_group()
    choice.add_argument(
        "--alone",
        nargs="+",
        type=Path,
        help="isolated worker raid reports for the same revision",
    )
    choice.add_argument(
        "--baseline",
        nargs="+",
        type=Path,
        help="paired control files, after the candidate reports",
    )
    args = parser.parse_args()
    games = load_games(args.reports)
    catalog = json.loads(args.catalog.read_text())["scenarios"]
    if not catalog:
        parser.error("no exercises in catalog")
    if args.baseline or args.alone:
        rows = list(
            compare(
                catalog,
                load_games(args.baseline or args.alone),
                games,
                alone=bool(args.alone),
            )
        )
        print(
            "Matched site win changes",
            dict(Counter(r["win_delta"] for r in rows if not r["excluded"])),
        )
        print(
            "Excluded exercises",
            dict(
                Counter(r["excluded"] for r in rows if r["site"] == 1 and r["excluded"])
            ),
        )
        raids = [
            r for r in rows if r["objective"] == "protect_workers" and not r["excluded"]
        ]
        if raids:
            print(len(raids), "matched mineral lines, prior and current totals")
            for key in ("original_workers_end", "original_mining_end", "mined"):
                print(
                    key,
                    sum(r["prior_" + key] for r in raids),
                    sum(r[key] for r in raids),
                )
        print("All candidate exercises including unmatched starts")
    else:
        rows = list(summarize(catalog, games))
    with args.output.open("w", newline="") as dst:
        writer = csv.DictWriter(dst, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)
    if args.alone:
        rows = list(summarize(catalog, games))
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
