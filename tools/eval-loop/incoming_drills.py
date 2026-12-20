"""Build pro field drills from incoming contacts seen by the defending player."""

import argparse
import gzip
import json
import math
from collections import Counter, defaultdict
from pathlib import Path

from archive_drills import collect, pro_fields
from archive_pairs import matcher
from archive_review import read, reference_keys
from drill_comparison import perspective, unit
from incoming_pairs import collect as captured_views
from pair_audit import matchup
from pair_drills import write_drills
from parallel_orders import player_group
from play_review import save
from replay_archive import OUTPUT


def defense_index(work, references):
    """Compare targets with targets and casualties with casualties."""
    groups = defaultdict(lambda: defaultdict(lambda: defaultdict(list)))
    for key, cohort in references:
        game = read(work / "sites" / (key + ".json.gz"))
        if game["sha"] != key or not game["year"]:
            raise ValueError(f"unexpected pro replay {key}")
        for row in game["sites"]:
            event = row["interaction"]
            kind = event["kind"]
            if kind not in ("target", "kill"):
                continue
            side = 3 - event["side"]
            pair = unit(event["target"]), unit(event["source"])
            site = perspective(row, side)
            site["key"] = "pro" + key
            groups[kind][cohort][matchup(game, side), site["role"], pair].append(site)
    return {
        kind: {cohort: matcher(group) for cohort, group in cohorts.items()}
        for kind, cohorts in groups.items()
    }


def compare(view, index, best, totals):
    """Retain evidence on both sides of the scoreline. Never rank by results."""
    totals["views"]["count"] += 1
    totals["views"]["truncated"] += int(view["truncated"])
    totals["events"].update(view["counts"])
    group = player_group(view["player"], view["opponent"], view["result"])
    totals["views"][group] += 1
    for row in view["rows"]:
        kind = row["kind"]
        peers = {}
        for cohort, find in index.get(kind, {}).items():
            hits = find(view["matchup"], row)
            if hits:
                peers[cohort] = hits
        local = {k: row[k] for k in ("loop", "pair", "tags", "kind", "event")}
        local.update(mid=view["mid"], evidence="incoming", group=group)
        collect(dict(row, peers=peers), local, best, totals[kind])
        counts = totals[f"{group}_{kind}"]
        counts["samples"] += 1
        if peers:
            counts["matched"] += 1
            counts["recent"] += int("recent" in peers)
            counts["without_return_order"] += int(row["return_order"] is None)
            yield dict(
                local,
                matchup=view["matchup"],
                role=row["role"],
                xy=row["xy"],
                peers=peers,
                loss=row["loss"],
                return_order=row["return_order"],
                player=view["player"],
                opponent=view["opponent"],
                result=view["result"],
            )


def additional(matches, existing):
    """Keep simultaneous fronts, skipping already covered pro positions."""
    centers = defaultdict(list)

    def frame(peer):
        return peer["key"], peer["side"], peer["loop"]

    for drill in existing:
        peer = drill["reference"]["pro"]
        centers[frame(peer)].append(peer["xy"])
    for peer, local in matches:
        if all(math.dist(peer["xy"], p) >= 32 for p in centers[frame(peer)]):
            yield peer, local


def mine(work, out, play, jobs, catalog=None):
    references = reference_keys(work)
    index = defense_index(work, references)
    best = {}
    totals = defaultdict(Counter)
    out.mkdir(parents=True, exist_ok=True)
    existing = json.loads(catalog.read_text())["scenarios"] if catalog else []
    with gzip.open(out / "incoming.jsonl.gz", "wt", compresslevel=2) as stream:
        for view in captured_views(work, out / "views", jobs):
            for row in compare(view, index, best, totals):
                stream.write(json.dumps(row, separators=(",", ":")) + "\n")
    fields = pro_fields(work, references, best, defender=True)
    matches = list(additional(fields, existing))
    print(dict(totals), flush=True)
    if matches:
        drills = write_drills(out, play, matches, parallel=True)
    else:
        drills = []
        save(
            out / "pair-drills.json", json.dumps({"schema_version": 3, "scenarios": []})
        )
    for drill in drills:
        pro = drill["reference"]["pro"]
        totals["year"][str(pro["year"])] += 1
        totals["drills"][pro["kind"]] += 1
    save(out / "coverage.json", json.dumps(totals, indent=2))
    return totals


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--play", type=Path, default=OUTPUT)
    parser.add_argument("--jobs", type=int, default=2)
    parser.add_argument("--catalog", type=Path, help="skip existing pro field drills")
    args = parser.parse_args()
    mine(args.work, args.out, args.play, args.jobs, args.catalog)
