"""Compare the same SC2 drill across controllers and match each front to pro orders."""

import argparse
import csv
import gzip
import json
import time
from collections import Counter, defaultdict
from pathlib import Path

from choice_contacts import BLINK_SIGNALS, WINDOW
from choice_report import complete_window
from drill_choices import group, local_file, review
from drill_gallery import describe
from drill_league import BASE, digest, load, write
from league_practice import comparable, displaced_start, front_qualification_problem, status, verdict


def opening_orders(row, deaths):
    """Measure orders to starting units strictly before the first friendly death."""
    start, end = row["start_loop"], row["end_loop"]
    opening = (row.get("fight_snapshots") or {}).get("start") or {}
    tags = {u["tag"] for u in opening.get("p1", []) if u.get("tag")}
    if (
        not tags
        or len(tags) != row.get("p1_start_cnt")
        or row.get("p1_command_log") is None
    ):
        return {}
    first = min(
        (
            tick
            for tag in tags
            if (tick := deaths.get(tag & 0xFFFFFFFF)) is not None
            and start <= tick <= end
        ),
        default=None,
    )
    cutoff = end + 1 if first is None else first
    reached = {
        actor
        for tick, _, result, actors, *_ in row["p1_command_log"]
        if result == 1 and start <= tick < cutoff
        for actor in actors
        if actor in tags
    }
    return {
        "starting_units": len(tags),
        "ordered_units": len(reached),
        "first_loss_loop": None if first is None else first - start,
    }


def extract(directory, index):
    path = directory / "arena.json"
    report = load(path)
    [row] = report["scenarios"]
    summary = {
        k: row.get(k)
        for k in (
            "id",
            "race",
            "enemy_race",
            "category",
            "p1_start_xy",
            "p2_bot",
            "rival_sha256",
            "rival_accepted",
            "arena_cx",
            "arena_cy",
            "duel_seed",
            "p1_start_types",
            "p2_start_types",
            "applied_p1_upgrade_ids",
            "applied_p2_upgrade_ids",
            "p1_lost_val",
            "p2_lost_val",
            "winner",
            "end_reason",
            "win_type",
            "scoring_mode",
            "start_loop",
            "end_loop",
            "runby_window",
            "concurrent",
            "two_base_valid",
            "fight_replay_sha256",
            "enemy_workers_killed",
            "enemy_minerals_gathered",
            "minerals_gathered",
            "recovery_minerals",
            "recovery_loops",
            "workers_lost",
            "net_econ_score",
            "pass_net_econ_min",
            "mining_uptime_pct",
            "mining_uptime_basis",
            "p1_ability_accepted",
            "allow_macro",
            "blocked_production",
            "macro_ability_cmds",
            "macro_buildings_built",
            "macro_workers_trained",
            "p1_alive_cnt",
            "p2_alive_cnt",
        )
    }
    if "decision_training" in row:
        summary["decision_training"] = row["decision_training"]
    summary["decision_auditor_sha256"] = report.get("decision_auditor_sha256")
    summary["windows"] = []
    try:
        [plan] = load(directory.parent / "case.json")["scenarios"]
        summary["planned_fronts"] = len(plan.get("fights") or [])
        [replay] = (directory / "replays").glob("*.SC2Replay")
        clip = describe(path, report, row, replay, {})
        if displaced_start(row, plan):
            summary["win_type"] = "invalid_setup"
            summary["setup_error"] = "displaced formation"
            return summary
        if (
            row.get("p1_command_log") is not None
            and row.get("scoring_mode") == "combat"
        ):
            from approach_review import casualties

            summary.update(opening_orders(row, casualties(replay, digest(replay))))
        for item in local_file((clip, plan)):
            outcome = review(item, index)
            summary["windows"].append(
                {
                    "tick": item["tick"],
                    "observed": bool(
                        (item["evidence"] or {}).get("selected")
                        and item["window"] == WINDOW
                    ),
                    "unlocated": item.get("unlocated"),
                    "front": item["front"],
                    "phase": item.get("phase", "opening"),
                    "complete": bool(complete_window(item)),
                    "after": item["after"],
                    "actions": (item["evidence"] or {}).get("actions", []),
                    "blink_orders": (item["evidence"] or {}).get("blink_orders"),
                    "peers": [
                        {
                            "patch": p["patch"],
                            "games": p["aligned"],
                            "blink_decoded": p["blink_decoded"],
                            "flags": p["review"],
                            "examples": [
                                (
                                    e["game"],
                                    e["side"],
                                    e["tick"],
                                    e["decisions"]["actions"],
                                    e["after"],
                                    e["decisions"].get("attack_scope"),
                                )
                                for e in p["examples"]
                                if e["aligned"]
                            ],
                        }
                        for p in outcome["peers"]
                        if p["aligned"]
                    ],
                }
            )
    except Exception as exc:  # noqa: BLE001 - keep malformed replay failures in the report
        summary["analysis_error"] = repr(exc)
    return summary


def shared_orders(a, b, *, later=False):
    # Later positions can diverge after a single order. Only compare the same
    # opening front and the same exact pro perspectives on the same patch.
    def matched(row):
        for w in row["windows"]:
            if later:
                eligible = w["phase"] == "later" and w["observed"]
            else:
                eligible = w["complete"] and w["phase"] == "opening"
            if eligible:
                for p in w["peers"]:
                    yield (
                        (w["front"], p["patch"], w["tick"] if later else None),
                        (
                            set(w["actions"]),
                            p.get("blink_decoded", False),
                            {tuple(e[:3]): e for e in p["examples"]},
                        ),
                    )

    left = dict(matched(a))
    for key, (other, other_blink, peers) in matched(b):
        if key not in left:
            continue
        own, own_blink, base = left[key]
        common = base.keys() & peers.keys()
        if len(common) < 3:
            continue
        for action in sorted(own ^ other):
            if action in BLINK_SIGNALS and not (own_blink and other_blink):
                continue
            votes = sum(action in base[k][3] for k in common)
            shared_only = None
            if action == "attack_order":
                # Only the exact same game, side and tick enter the vote.
                # Older caches did not retain selection scope.
                rows = [table[k] for table in (base, peers) for k in common]
                if all(len(e) > 5 and e[5] is not None for e in rows):
                    shared_only = sum(
                        bool(base[k][5]["shared"] and not base[k][5]["local"])
                        for k in common
                    )
            yield {
                **({"tick": key[2]} if later else {}),
                "front": key[0],
                "patch": key[1],
                "games": len(common),
                "action": action,
                "pro_seen": votes,
                "pro_shared_attack_only": shared_only,
                "control": action in own,
                "challenger": action in other,
            }


def economy_pair(control, challenger):
    """Compare only matched, complete mineral defenses over the same duration."""
    if any(
        r.get("scoring_mode") != "mineral-defense"
        or r["end_reason"] != "mineral_defense_complete"
        or any(
            r.get(k) is None
            for k in (
                "start_loop",
                "end_loop",
                "minerals_gathered",
                "workers_lost",
                "net_econ_score",
                "pass_net_econ_min",
            )
        )
        for r in (control, challenger)
    ):
        return None
    loops = control["end_loop"] - control["start_loop"]
    if (
        loops <= 0
        or challenger["end_loop"] - challenger["start_loop"] != loops
        or challenger["pass_net_econ_min"] != control["pass_net_econ_min"]
        or comparable(control, challenger) != "paired"
    ):
        return None
    result = {"loops": loops, "threshold": control["pass_net_econ_min"]}
    # Different clear times leave different amounts of time to harvest.
    for prefix, row in (("control_", control), ("", challenger)):
        for key in ("recovery_loops", "recovery_minerals"):
            if row.get(key) is not None:
                result[prefix + key] = row[key]
    for key, label in (
        ("minerals_gathered", "minerals"),
        ("workers_lost", "lost"),
        ("net_econ_score", "net"),
    ):
        result["control_" + label] = control[key]
        result[label] = challenger[key]
        result[label + "_delta"] = challenger[key] - control[key]
    if all(
        r.get("mining_uptime_basis") == "active-order"
        and r.get("mining_uptime_pct") is not None
        for r in (control, challenger)
    ):
        result["uptime_delta_pp"] = round(
            challenger["mining_uptime_pct"] - control["mining_uptime_pct"], 2
        )
    return result


def write_csv(path, rows, cols):
    temp = path.with_suffix(".tmp")
    with temp.open("w", newline="") as f:
        out = csv.DictWriter(f, fieldnames=cols.split())
        out.writeheader()
        out.writerows(rows)
    temp.replace(path)


FRONT_FIELDS = [
    "result",
    "reason",
    "orders",
    "local_orders",
    "first_order",
    "first_damage",
    "end_loop",
    "ours_alive",
    "enemy_alive",
    "ours_on_site",
    "enemy_on_site",
]


def report(roots, out, index, version):
    stats = defaultdict(Counter)
    pairs = []
    economy = []
    raids = []
    fronts = []
    actions = []
    later = []
    seen = Counter()
    for root in roots:
        if not (root / "plan.json").exists():
            continue
        for item in load(root / "plan.json")["fixtures"]:
            control = None
            for name in item["bots"]:
                tally = stats[name]
                tally["scheduled"] += 1
                directory = root / item["case"] / name
                path = directory / "status.json"
                if not path.exists():
                    continue
                state = load(path)["state"]
                tally["finished"] += 1
                if state != "played":
                    tally["failed"] += 1
                    continue
                cache = directory / ("analysis-" + version + ".json")
                if not cache.exists():
                    write(cache, extract(directory, index))
                row = load(cache)
                if status(row) in ("incomplete", "unscored"):
                    row["windows"] = []
                if row.get("analysis_error"):
                    tally["unreadable"] += 1
                for w in row["windows"]:
                    if not w["complete"]:
                        continue
                    tally["complete"] += 1
                    tally["matched"] += any(p["games"] >= 3 for p in w["peers"])
                if status(row) in ("incomplete", "unscored"):
                    tally["failed"] += 1
                training = row.get("decision_training")
                qualifications = (training.get("fronts") or []) if isinstance(training, dict) else []
                for site, fight in enumerate(
                    (row.get("concurrent") or {}).get("fights", [])
                ):
                    qualification = qualifications[site] if site < len(qualifications) else {}
                    side_orders = {
                        v["side"]: v.get("tactical_orders") for v in qualification.get("sides", [])
                    }
                    fronts.append(
                        {
                            "id": item["id"],
                            "bot": name,
                            "site": site,
                            "status": status(row),
                            "qualification": qualification.get("status"),
                            "p1_tactical_orders": side_orders.get(1),
                            "p2_tactical_orders": side_orders.get(2),
                            **{key: fight.get(key) for key in FRONT_FIELDS},
                            "directory": str(directory),
                        }
                    )
                if status(row) in ("no accepted orders", "no army orders"):
                    tally["passive"] += 1
                if front_qualification_problem(row):
                    tally["front_excluded"] += 1
                if window := row.get("runby_window"):
                    raids.append(
                        {
                            "bot": name,
                            "id": item["id"],
                            "map": item["map"],
                            "status": status(row),
                            "end_reason": row["end_reason"],
                            "elapsed": row["end_loop"] - row["start_loop"],
                            **window,
                            "workers_killed": row["enemy_workers_killed"],
                            "minerals_gathered": row["enemy_minerals_gathered"],
                            "attacker_losses": row["p1_lost_val"],
                            "directory": str(directory),
                        }
                    )
                if name == BASE:
                    control = row
                    continue
                reason = comparable(control, row) if control else "missing control"
                seen[reason] += 1

                def score(game):
                    return {"Mothman-P1": 1, "Mothman-P2": -1, "Mothman": 1, "MicroDummy": -1, "Draw": 0}[game["winner"]]

                def trade(game):
                    return game["p2_lost_val"] - game["p1_lost_val"]

                diff = delta = ""
                if reason == "paired":
                    diff = score(row) - score(control)
                    if details := economy_pair(control, row):
                        economy.append(
                            {
                                "bot": name,
                                "id": item["id"],
                                "control": verdict(control),
                                "challenger": verdict(row),
                                **details,
                            }
                        )
                    delta = trade(row) - trade(control)
                    tally["pairs"] += 1
                    tally[
                        "better" if diff > 0 else "worse" if diff < 0 else "same"
                    ] += 1
                    for entry in shared_orders(control, row):
                        votes = 2 * entry["pro_seen"] - entry["games"]
                        if votes:
                            closer = (votes > 0) == entry["challenger"]
                            tally["closer" if closer else "farther"] += 1
                        actions.append(dict(bot=name, id=item["id"], **entry))
                    for entry in shared_orders(control, row, later=True):
                        later.append(dict(bot=name, id=item["id"], **entry))
                pairs.append(
                    {
                        "bot": name,
                        "id": item["id"],
                        "category": row["category"],
                        "status": reason,
                        "challenger": verdict(row),
                        "control": verdict(control) if control else "",
                        "verdict_delta": diff,
                        "trade_delta": delta,
                        **{
                            prefix + field: source.get(field)
                            for prefix, source in (
                                ("", row),
                                ("control_", control or {}),
                            )
                            for field in (
                                "starting_units",
                                "ordered_units",
                                "first_loss_loop",
                            )
                        },
                        "orders": json.dumps(row["p1_ability_accepted"]),
                        "control_orders": json.dumps(control["p1_ability_accepted"])
                        if control
                        else "",
                        "directory": str(directory),
                    }
                )
    write_csv(
        out / "fronts.csv",
        fronts,
        "id bot site status qualification p1_tactical_orders p2_tactical_orders "
        + " ".join(FRONT_FIELDS) + " directory",
    )
    write_csv(
        out / "runbys.csv",
        raids,
        "bot id map status end_reason elapsed complete owner_loop limit workers_killed workers_cleared_at "
        "minerals_gathered hall_remaining hall_lost_at attacker_losses directory",
    )
    write_csv(
        out / "economy.csv",
        economy,
        "bot id control challenger loops threshold control_minerals minerals minerals_delta "
        "control_lost lost lost_delta control_net net net_delta uptime_delta_pp "
        "control_recovery_loops control_recovery_minerals recovery_loops recovery_minerals",
    )
    write_csv(
        out / "pairs.csv",
        pairs,
        "bot id category status challenger control verdict_delta trade_delta orders control_orders directory "
        "starting_units ordered_units first_loss_loop control_starting_units control_ordered_units control_first_loss_loop",
    )
    write_csv(
        out / "later-review.csv",
        later,
        "bot id tick front patch games action pro_seen control challenger pro_shared_attack_only",
    )
    write_csv(
        out / "orders.csv",
        actions,
        "bot id front patch games action pro_seen control challenger pro_shared_attack_only",
    )
    write(
        out / "progress.json", {"time": time.time(), "bots": stats, "comparisons": seen}
    )
    lines = [
        "# Tactical drill comparisons",
        "",
        "Each row compares a bot with Mothman against the same opponent. Better and worse count changes in the drill verdict. The same seed and spawn can still give different unit positions.",
        "",
        "Passive includes games without accepted orders and fixed combat drills where no starting army received an order. Live concurrent comparisons require replay qualification for every front in both arms. See fronts.csv for qualification, local commands, and survivors.",
        "",
        "Pro windows count complete local decisions with at least three aligned games on one patch. orders.csv compares the same opening front and pro examples. The ungraded later-review.csv matches the same front, tick and pro examples, but positions can be missing and the battles can diverge. Closer and farther count differing opening actions that agree with or diverge from a pro majority, excluding ties. They do not establish optimal play. For attack_order, pro_shared_attack_only counts the games in pro_seen where every counted attack also selected units outside this group. Blanks indicate other actions or unavailable selection data.",
        "",
        "| Bot | Finished / scheduled | Failed | Passive | Front excluded | Paired | Better | Same | Worse | Pro windows / complete | Closer / farther |",
        "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for name, c in sorted(stats.items()):
        lines.append(
            f"| {name} | {c['finished']} / {c['scheduled']} | {c['failed']} | {c['passive']} | {c['front_excluded']} | {c['pairs']} | {c['better']} | {c['same']} | {c['worse']} | {c['matched']} / {c['complete']} | {c['closer']} / {c['farther']} |"
        )
    if raids:
        lines.extend(
            [
                "",
                "## Mineral line attacks",
                "",
                (
                    "[Review worker kills, income and town hall survival](runbys.csv). "
                    "Check pairs.csv for matched starts. An early game victory ends the measurement "
                    "before the deadline and stays out of equal-duration comparisons."
                ),
            ]
        )
    if economy:
        tied = [r for r in economy if r["control"] == r["challenger"]]
        higher = sum(r["net_delta"] > 0 for r in tied)
        lower = sum(r["net_delta"] < 0 for r in tied)
        lines.extend(
            [
                "",
                "## Mineral defense",
                "",
                (
                    f"Of {len(economy)} matched defenses, {len(tied)} had the same verdict. "
                    f"Within those ties the challenger had a higher net score in {higher} and a lower score in {lower}."
                ),
                "",
                (
                    "[Compare income and worker losses](economy.csv) over equal time windows. "
                    "Deltas subtract Mothman from the challenger. Positive lost_delta means more workers died. "
                    "Mining uptime differences are in percentage points and require active mining orders on both sides."
                ),
            ]
        )
    lines.extend(
        [
            "",
            "## Pair checks",
            "",
            *(f"- {reason} ({count})" for reason, count in seen.most_common()),
        ]
    )
    temp = out / "progress.tmp"
    temp.write_text("\n".join(lines) + "\n")
    temp.replace(out / "progress.md")
    return sum(c["finished"] for c in stats.values())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("roots", type=Path, nargs="+")
    parser.add_argument("--pro", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--watch", type=int, default=0)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    with gzip.open(args.pro, "rt") as src:
        index = group(json.loads(line) for line in src)
    version = digest(args.pro)[:10] + "-" + digest(Path(__file__))[:10]
    while True:
        n = report(args.roots, args.out, index, version)
        print(n, "finished", flush=True)
        if not args.watch or (
            all((p / "plan.json").exists() for p in args.roots)
            and n
            == sum(
                len(i["bots"])
                for p in args.roots
                for i in load(p / "plan.json")["fixtures"]
            )
        ):
            break
        time.sleep(args.watch)


if __name__ == "__main__":
    main()
