"""Mine separated pre-event setups and test their references in player vision."""

import argparse
import hashlib
import json
import math
import sqlite3
from collections import Counter, defaultdict
from functools import lru_cache
from pathlib import Path

from archive_review import read, validated_frames
from drill_comparison import RADIUS, dice, perspective, unit
from pair_audit import STEP, active, on_screen, outcome, visible_context
from play_review import HALLS, save
from situations import STATIC


def separated(rows, limit):
    """Largest subset up to limit. A greedy first point can block two others."""
    best = []

    def visit(chosen, remaining):
        nonlocal best
        if len(chosen) > len(best):
            best = chosen
        while len(best) < limit and len(chosen) + len(remaining) > len(best):
            pick = remaining.pop()
            visit(
                chosen + [pick],
                [r for r in remaining if math.dist(r["xy"], pick["xy"]) >= 32],
            )

    # Keep the first pair at a given center. Recompute after screening visibility.
    unique = {}
    for row in rows:
        unique.setdefault(tuple(row["xy"]), row)
    visit([], list(reversed(list(unique.values()))))
    return best


def candidates(sites, count, cohorts):
    by_time = defaultdict(list)
    for s in sites:
        e = s["interaction"]
        if e["kind"] not in ("target", "kill") or e["loop"] <= s["loop"]:
            continue
        for cohort in cohorts:
            peer = s.get("peers", {}).get(cohort, {}).get("direct")
            if peer:
                by_time[s["loop"]].append(
                    {"xy": s["xy"], "event": e, "cohort": cohort, "peer": peer}
                )
                break
    for t, rows in sorted(by_time.items()):
        if len(separated(rows, count)) == count:
            yield {"tick": t, "options": rows}


@lru_cache(maxsize=32)
def pro_sites(root, key):
    game = read(root / "sites" / (key.removeprefix("pro") + ".json.gz"))
    return {
        (s["loop"], e["loop"], tuple(e["tags"]), e["kind"]): {
            "players": game["players"],
            "armies": s["armies"],
            "bases": s["bases"],
            "xy": s["xy"],
        }
        for s in game["sites"]
        if (e := s["interaction"])["kind"] in ("target", "kill")
    }


def mine(root, count, cohorts):
    progress = json.loads((root / "progress.json").read_text())
    if progress["processed"] != progress["requested"]:
        raise ValueError("wait for the tracker pass to finish")
    # A partial refresh can contain games scored against two different pro pools.
    with sqlite3.connect(f"file:{root}/archive.sqlite?mode=ro", uri=True) as db:
        records = db.execute(
            "select sha,reference,counts from results where cohort='other' and error='' order by sha"
        ).fetchall()
    revisions = {r[1] for r in records}
    if len(records) != progress["counts"]["other"]["games"] or len(revisions) != 1:
        raise ValueError("wait for a complete tracker pass with one reference revision")
    games = {}
    for sha, _, raw in records:
        stats = json.loads(raw)
        if (
            sum(
                stats.get(f"{year}_{kind}_direct", 0)
                for year in cohorts
                for kind in ("kill", "target")
            )
            < count
        ):
            continue
        game = read(root / "sites" / (sha + ".json.gz"))
        rows = list(candidates(game["sites"], count, cohorts))
        if not rows:
            continue
        for row in rows:
            for opt in row["options"]:
                peer = opt["peer"]
                ref = pro_sites(root, peer["key"])
                opt["pro"] = ref[
                    peer["loop"], peer["event"], tuple(peer["tags"]), peer["kind"]
                ]
        games[sha] = {"map": game["map"], "players": game["players"], "setups": rows}
    queue = json.loads((root / "vision/in/queue.json").read_text())
    jobs = [g for g in queue if g["sha"] in games]
    excluded = json.loads((root / "vision/excluded.json").read_text())
    missing = {
        k: excluded.get(k, "not staged")
        for k in games.keys() - {g["sha"] for g in jobs}
    }
    return {
        "revision": revisions.pop(),
        "count": count,
        "cohorts": cohorts,
        "scanned": len(records),
        "games": jobs,
        "missing": missing,
        "replays": games,
    }


def inspect_pair(opt, frame, side):
    """Recompute the local match without unseen units or future positions."""
    e = opt["event"]
    if not on_screen(e, frame, side):
        return None
    a, b = [frame[tag] for tag in e["tags"]]
    if (unit(a[2]), unit(b[2])) != (unit(e["source"]), unit(e["target"])):
        return None
    if math.dist(a[3:5], b[3:5]) > 2 * RADIUS:
        return None
    xy = [(x + y) / 2 for x, y in zip(a[3:5], b[3:5])]
    # Tracker rosters include defenses but omit production buildings.
    nearby = {
        i: u for i, u in frame.items() if not u[5] or u[2] in STATIC or u[2] in HALLS
    }
    armies, bases = visible_context(nearby, side, xy)
    local = perspective({"armies": armies, "bases": bases}, e["side"])
    ref = perspective(opt["pro"], opt["peer"]["side"])
    overlap = min(dice(local[k], ref[k]) for k in ("our", "enemy"))
    tags = e["tags"] if side == e["side"] else e["tags"][::-1]
    return {
        "xy": xy,
        "tags": tags,
        "armies": armies,
        "role": perspective({"armies": armies, "bases": bases}, side)["role"],
        "reference_role": ref["role"],
        "overlap": overlap,
        "matched": local["role"] == ref["role"] and overlap >= 2 / 3,
    }


def check_setup(setup, frames, side, stop, deaths, count):
    start, options = setup["tick"], setup["options"]
    if start not in frames:
        return {"tick": start, "status": "truncated"}
    result = {
        "tick": start,
        "status": "observed",
        "visible": None,
        "matched": None,
        "sites": [],
    }
    first = [{} for _ in options]
    end = max(opt["event"]["loop"] for opt in options)
    for t in range(start, min(end, stop), STEP):
        frame = frames[t]
        attacks = {(a, b) for a, b, _ in active(frame)}
        seen = []
        for i, opt in enumerate(options):
            if t >= opt["event"]["loop"]:
                continue
            row = inspect_pair(opt, frame, side)
            if row is None:
                continue
            first[i].setdefault("visible", t)
            if tuple(row["tags"]) in attacks:
                first[i].setdefault("attack", t)
            if row["matched"]:
                first[i].setdefault("matched", t)
            seen.append(dict(row, index=i))
        for name, rows in (
            ("visible", seen),
            ("matched", [r for r in seen if r["matched"]]),
        ):
            if result[name] is not None:
                continue
            group = separated(rows, count)
            if len(group) == count:
                result[name] = {"tick": t, "sites": group}
    for opt, times in zip(options, first):
        e = opt["event"]
        tags = e["tags"] if side == e["side"] else e["tags"][::-1]
        loss = outcome({"loop": start, "tags": tags}, deaths, stop)
        result["sites"].append(dict(times, tags=tags, loss=loss))
    if end > stop:
        result["status"] = "partial"
    return result


def study_id(study):
    return hashlib.sha256(json.dumps(study, sort_keys=True).encode()).hexdigest()


def score(root, study):
    totals = Counter(
        requested=len(study["games"]), excluded_replays=len(study["missing"])
    )
    results = []
    for job in study["games"]:
        key = job["sha"]
        path = root / "vision/out" / (job["mid"] + ".json.gz")
        if not path.exists():
            totals[
                "failed"
                if path.with_suffix("").with_suffix(".error").exists()
                else "pending"
            ] += 1
            continue
        game = read(root / "sites" / (key + ".json.gz"))
        data = json.loads((root / "pairs" / (key + ".json")).read_text())
        frames, stop = validated_frames(job, read(path), game, data)
        deaths = {e[4]: e[0] for e in data["events"] if e[1] == "kill"}
        setups = [
            check_setup(s, frames, job["side"], stop, deaths, study["count"])
            for s in study["replays"][key]["setups"]
        ]
        results.append({"job": job, "setups": setups, "result": game["result"]})
        totals["views"] += 1
        for s in setups:
            totals[s["status"]] += 1
            if s["status"] != "observed":
                continue
            for field in ("visible", "matched"):
                if s[field]:
                    totals[field] += 1
                    totals[field + "_at_start"] += int(s[field]["tick"] == s["tick"])
    return {
        "study_id": study_id(study),
        "revision": study["revision"],
        "count": study["count"],
        "cohorts": study["cohorts"],
        "totals": totals,
        "results": results,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("mine", "score"))
    parser.add_argument("archive", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--locations", type=int, choices=range(2, 6), default=3)
    parser.add_argument("--include-2024", action="store_true")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    path = args.output / "contacts.json"
    if args.mode == "mine":
        cohorts = ["recent", "2024"] if args.include_2024 else ["recent"]
        study = mine(args.archive, args.locations, cohorts)
        save(path, json.dumps(study))
        print(len(study["replays"]), "games,", len(study["games"]), "compatible views")
    else:
        result = score(args.archive, json.loads(path.read_text()))
        save(args.output / "scores.json", json.dumps(result))
        print(dict(result["totals"]))


if __name__ == "__main__":
    main()
