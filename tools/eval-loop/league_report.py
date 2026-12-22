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
    summary["windows"] = []
    try:
        [replay] = (directory / "replays").glob("*.SC2Replay")
        clip = describe(path, report, row, replay, {})
        [plan] = load(directory.parent / "case.json")["scenarios"]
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


def status(row):
    if (
        row["end_reason"] in ("early_match_end", "error")
        or row["win_type"] == "invalid_setup"
    ):
        return "incomplete"
    if row["winner"] not in ("Mothman", "MicroDummy", "Draw"):
        return "unscored"
    if not row["allow_macro"] and (
        row["macro_buildings_built"] or row["macro_workers_trained"]
    ):
        return "extra production"
    if not sum((row["p1_ability_accepted"] or {}).values()):
        return "no accepted orders"
    return "played"


def verdict(row):
    # The legacy duel wire format calls player one "Mothman" for all controllers.
    if status(row) in ("incomplete", "unscored"):
        return ""
    return {"Mothman": "win", "MicroDummy": "loss", "Draw": "draw"}[row["winner"]]


def comparable(a, b):
    if status(a) != "played":
        return "control " + status(a)
    if status(b) != "played":
        return status(b)
    for k in (
        "id",
        "duel_seed",
        "p1_start_xy",
        "arena_cx",
        "arena_cy",
        "p1_start_types",
        "p2_start_types",
        "applied_p1_upgrade_ids",
        "applied_p2_upgrade_ids",
    ):
        if a[k] != b[k] or (
            k in ("duel_seed", "p1_start_xy") and not a[k] and a[k] != 0
        ):
            return "different or unknown " + k
    return "paired"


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


def write_csv(path, rows, cols):
    temp = path.with_suffix(".tmp")
    with temp.open("w", newline="") as f:
        out = csv.DictWriter(f, fieldnames=cols.split())
        out.writeheader()
        out.writerows(rows)
    temp.replace(path)


def report(roots, out, index, version):
    stats = defaultdict(Counter)
    pairs = []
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
                if status(row) == "no accepted orders":
                    tally["passive"] += 1
                if name == BASE:
                    control = row
                    continue
                reason = comparable(control, row) if control else "missing control"
                seen[reason] += 1

                def score(game):
                    return {"Mothman": 1, "MicroDummy": -1, "Draw": 0}[game["winner"]]

                def trade(game):
                    return game["p2_lost_val"] - game["p1_lost_val"]

                diff = delta = ""
                if reason == "paired":
                    diff = score(row) - score(control)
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
                        "orders": json.dumps(row["p1_ability_accepted"]),
                        "control_orders": json.dumps(control["p1_ability_accepted"])
                        if control
                        else "",
                        "directory": str(directory),
                    }
                )
    write_csv(
        out / "pairs.csv",
        pairs,
        "bot id category status challenger control verdict_delta trade_delta orders control_orders directory",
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
        "Each row compares a bot with Mothman against the same scripted opponent. Better and worse count changes in the drill verdict. The same seed and spawn can still give different unit positions.",
        "",
        "Pro windows count complete local decisions with at least three aligned games on one patch. orders.csv compares the same opening front and pro examples. The ungraded later-review.csv matches the same front, tick and pro examples, but positions can be missing and the battles can diverge. Closer and farther count differing opening actions that agree with or diverge from a pro majority, excluding ties. They do not establish optimal play. For attack_order, pro_shared_attack_only counts the games in pro_seen where every counted attack also selected units outside this group. Blanks indicate other actions or unavailable selection data.",
        "",
        "| Bot | Finished / scheduled | Failed | No accepted orders | Paired | Better | Same | Worse | Pro windows / complete | Closer / farther |",
        "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for name, c in sorted(stats.items()):
        lines.append(
            f"| {name} | {c['finished']} / {c['scheduled']} | {c['failed']} | {c['passive']} | {c['pairs']} | {c['better']} | {c['same']} | {c['worse']} | {c['matched']} / {c['complete']} | {c['closer']} / {c['farther']} |"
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
