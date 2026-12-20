"""Mine direct pro field examples from all indexed duels and reviewed player views."""

import argparse
import gzip
import json
import sqlite3
from collections import Counter, defaultdict
from pathlib import Path

from archive_casts import Support, reference_casts, write_casts
from archive_review import read, reference_keys, review_revision
from drill_comparison import unit
from pair_drills import write_drills
from play_review import save
from replay_archive import OUTPUT


def collect(row, local, best, counts):
    direct = []
    for cohort, match in row.get("peers", {}).items():
        peer = match.get("direct")
        if peer and peer["overlap"] >= 2 / 3:
            direct.append((cohort, peer))
            counts[cohort + "_direct"] += 1
    if not direct:
        return
    counts["either_direct"] += 1
    if row.get("bases") or row.get("role", "field") != "field":
        return
    counts["field_direct"] += 1
    for cohort, peer in direct:
        key = peer["key"], peer["loop"], peer["side"], tuple(peer["tags"])
        # Retain one source per pro interaction, without consulting the outcome.
        rank = peer["overlap"], local["evidence"] == "vision"
        if key not in best or rank > best[key][0]:
            best[key] = rank, cohort, peer, local


def tracker_sites(game, best, counts):
    counts["games"] += 1
    for row in game["sites"]:
        event = row["interaction"]
        if event["kind"] not in ("target", "kill"):
            continue
        counts["pairs"] += 1
        local = {
            "mid": f"{game['sha']}-{event['side']}",
            "loop": row["loop"],
            "tags": event["tags"],
            "pair": [unit(event["source"]), unit(event["target"])],
            "evidence": "tracker",
            "event": event["loop"],
            "kind": event["kind"],
        }
        collect(row, local, best, counts)


def player_view(review, best, counts):
    counts["views"] += 1
    counts["truncated"] += review["counts"]["truncated"]
    for kill in review["kills"]:
        counts["kills"] += 1
        counts["tracker"] += kill["tracker"]
        counts["same_tick"] += kill["same_tick"]
        counts["seen_before"] += kill["last_seen"] is not None
    for row in review["attacks"]:
        counts["pairs"] += 1
        local = {k: row[k] for k in ("loop", "tags", "pair")}
        local.update(mid=review["job"]["mid"], evidence="vision")
        collect(row, local, best, counts)


def pro_fields(work, references, best, *, defender=False):
    """Rejoin compact peer links on the original side, loop and both full tags."""
    for key, cohort in references:
        game = read(work / "sites" / (key + ".json.gz"))
        for row in game["sites"]:
            e = row["interaction"]
            if e["kind"] not in ("target", "kill") or row["bases"]:
                continue
            side = 3 - e["side"] if defender else e["side"]
            tags = e["tags"][::-1] if defender else e["tags"]
            identity = "pro" + key, row["loop"], side, tuple(tags)
            if identity not in best:
                continue
            _, expected, peer, local = best.pop(identity)
            pair = [unit(e["source"]), unit(e["target"])]
            if defender:
                pair.reverse()
            if (cohort, e["loop"], e["kind"], row["patch"]) != (
                expected,
                peer["event"],
                peer["kind"],
                peer["patch"],
            ) or local["pair"] != pair:
                raise ValueError(f"pro interaction changed {identity}")
            fields = {k: row[k] for k in ("map", "players", "xy", "armies", "upgrades")}
            yield dict(peer, **fields, cohort=cohort, year=game["year"]), local
    if best:
        raise ValueError(f"{len(best)} pro interactions absent from reference index")


def mine(work, out, play):
    refs = reference_keys(work)
    groups = defaultdict(Counter)
    best = {}
    with sqlite3.connect(f"file:{work}/archive.sqlite?mode=ro", uri=True) as db:
        rows = db.execute(
            "select sha,cohort,error from results order by sha"
        ).fetchall()
    out.mkdir(parents=True, exist_ok=True)
    index = reference_casts(work, refs)
    totals = defaultdict(Support)
    with gzip.open(out / "casts.jsonl.gz", "wt", compresslevel=3) as stream:
        for key, cohort, error in rows:
            groups["inventory"][cohort if not error else "failed"] += 1
            if cohort != "other" or error:
                continue
            game = read(work / "sites" / (key + ".json.gz"))
            if game["sha"] != key or game["year"]:
                raise ValueError(f"unexpected replay identity {key}")
            tracker_sites(game, best, groups["tracker"])
            write_casts(game, index, stream, totals)
    groups["casts"] = [
        {"group": g, "evidence": e, "cohort": c, "spell": s, **support.summary()}
        for (g, e, c, s), support in sorted(totals.items())
    ]
    print(dict(groups["tracker"]), flush=True)
    root = work / "vision"
    if (root / "comparisons.sqlite").exists():
        with sqlite3.connect(f"file:{root}/comparisons.sqlite?mode=ro", uri=True) as db:
            views = db.execute(
                "select mid from reviews where revision=? and error='' order by mid",
                (review_revision(refs),),
            ).fetchall()
        games = set()
        for (mid,) in views:
            data = read(root / "reviews" / (mid + ".json.gz"))
            if data["job"]["mid"] != mid:
                raise ValueError(f"unexpected player identity {mid}")
            games.add(data["job"]["sha"])
            player_view(data, best, groups["vision"])
        groups["vision"]["games"] = len(games)
        print(dict(groups["vision"]), flush=True)
    for _, cohort, _, _ in best.values():
        groups["pro_interactions"][cohort] += 1
    drills = write_drills(out, play, pro_fields(work, refs, best), parallel=True)
    for drill in drills:
        source = drill["reference"]
        groups["drills"][source["pro"]["cohort"]] += 1
        groups["year"][str(source["pro"]["year"])] += 1
        groups["local_evidence"][source["local"]["evidence"]] += 1
        matchup = drill["our_race"][0] + "v" + drill["enemy_race"][0]
        groups[source["pro"]["cohort"] + "_matchups"][matchup] += 1
    save(out / "coverage.json", json.dumps(groups, indent=2))
    return groups


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--play", type=Path, default=OUTPUT)
    args = parser.parse_args()
    mine(args.work, args.out, args.play)
