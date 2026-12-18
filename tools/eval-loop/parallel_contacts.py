"""Find overlapping defenses of distinct completed bases in the ladder training sample."""

import argparse
import hashlib
import json
import re
import sqlite3
from collections import Counter
from contextlib import closing
from itertools import combinations
from pathlib import Path

from decision_mining import credited_losses, local_sample
from play_review import BASE, FPS
from replay_archive import load
from situations import SCOUTS, STATIC, WINDOW

MAX_SECONDS = 4


def cohort(raw):
    prefix, _, body = raw.partition(b"=")
    if prefix != b"const EXPOSURE":
        raise ValueError("unexpected exposure.js header")
    games = {}
    for row in json.loads(body)["ladder"]:
        for game, (sha, side, _) in row["games"].items():
            mid = int(game)
            if not re.fullmatch("[a-f0-9]{64}", sha) or side not in (1, 2):
                raise ValueError(f"invalid replay reference for {mid}")
            key = sha, side, row["entry"]
            if games.setdefault(mid, key) != key:
                raise ValueError(f"ambiguous game {mid}")
    if len({sha for sha, _, _ in games.values()}) != len(games):
        raise ValueError("multiple game IDs refer to one replay")
    return games


def windows(db, sha, side):
    rows = db.execute(
        """select seq,tick,x,y,threat,context,outcome from cases
           where sha=? and side=? and role='defend' and complete=1
           order by tick,seq""",
        (sha, side),
    )
    for row in rows:
        ctx = json.loads(row["context"])
        if (
            ctx["site"] in ("main", "expansion")
            and not ctx["scout"]
            and row["threat"] != "Unknown"
        ):
            yield dict(row, ctx=ctx)


def contact(row, positions, locations, side, url):
    """Rebuild the sample to identify shared unit indices and stale observations."""
    t, x, y = row["tick"], row["x"], row["y"]
    ctx = row["ctx"]
    sample = [[], []]
    for tick, owner, name, idx in local_sample(positions, t, x, y):
        if name not in SCOUTS and name not in STATIC and not name.startswith("Beacon"):
            sample[int(owner != side)].append(
                {
                    "index": idx,
                    "type": name,
                    "tick": tick,
                    "at_contact": tick == t,
                    "xy": locations[tick, idx],
                }
            )
    if [Counter(u["type"] for u in team) for team in sample] != ctx["sample"]:
        raise ValueError(f"stale position samples for {url}")
    outcome = json.loads(row["outcome"])
    return {
        "seq": row["seq"],
        "url": url,
        "tick": t,
        "xy": [x, y],
        "site": ctx["site"],
        "threat": row["threat"],
        "static": ctx["static"],
        "parallel": ctx["parallel"],
        "ours": sample[0],
        "theirs": sample[1],
        "workers_lost_at_contact": ctx["hit"],
        "workers_lost": outcome["worker"][0],
        "credited": credited_losses(outcome, row["threat"]),
    }


def defenses(db, folder, mid, key, counts):
    sha, side, entry = key
    bots = db.execute(
        """select map,matchup,result,name,side from games join sides using(sha)
           where sha=? and source='archive' and split='train' and error='' and bot""",
        (sha,),
    ).fetchall()
    if len(bots) != 1 or (bots[0]["side"], bots[0]["name"]) != (side, entry):
        raise ValueError(f"expected one matching training bot for game {mid}")
    contacts = {}
    indices = {}
    pairs = []
    page = (folder / "index.html").as_uri()
    game = None
    for a, b in combinations(windows(db, sha, side), 2):
        if b["tick"] - a["tick"] > MAX_SECONDS * FPS:
            continue
        points = {(r["x"], r["y"]) for r in (a, b)}
        if len(points) != 2:
            continue
        counts["nearby_pairs"] += 1
        if not all(r["threat"] in r["ctx"]["sample"][1] for r in (a, b)):
            continue
        counts["named_pairs"] += 1
        if game is None:
            game = load(folder.parent, sha)
            positions = sorted(game["positions"], key=lambda p: p[0])
            locations = {(t, i): [x, y] for t, _, _, x, y, i in positions}
        # Each structure must be complete for the entire interval between contacts.
        if not points <= {
            (x, y)
            for _, owner, name, x, y, ready, dead, *_ in game["buildings"]
            if owner == side
            and name in BASE
            and ready is not None
            and ready <= a["tick"]
            and (dead is None or dead > b["tick"])
        }:
            continue
        counts["completed_pairs"] += 1
        for r in (a, b):
            seq = r["seq"]
            if seq not in contacts:
                c = contact(r, positions, locations, side, f"{page}#{sha}:{side}:{seq}")
                contacts[seq] = c
                indices[seq] = {u["index"] for u in c["ours"] + c["theirs"]}
        i, j = a["seq"], b["seq"]
        if indices[i].isdisjoint(indices[j]):
            pairs.append([i, j])
    if not pairs:
        return None
    # Three simultaneous defenses can form three pairs. Count each outcome once.
    used = {seq for pair in pairs for seq in pair}
    kept = [contacts[seq] for seq in sorted(used)]
    result = {1: "win", 2: "loss", 3: "draw"}.get(bots[0]["result"], "unknown")
    counts["games"] += 1
    counts["wins"] += result == "win"
    counts["pairs"] += len(pairs)
    counts["contacts"] += len(kept)
    counts["workers_lost"] += sum(c["workers_lost"] for c in kept)
    counts["credited"] += sum(c["credited"] for c in kept)
    counts["workers_lost_at_contact"] += sum(c["workers_lost_at_contact"] for c in kept)
    counts["pairs_without_worker_loss"] += sum(
        all(
            not (contacts[k]["workers_lost"] or contacts[k]["workers_lost_at_contact"])
            for k in pair
        )
        for pair in pairs
    )
    return {
        "mid": mid,
        "sha": sha,
        "side": side,
        "entry": entry,
        "map": bots[0]["map"],
        "match": bots[0]["matchup"],
        "result": result,
        "pairs": pairs,
        "contacts": kept,
    }


def report(folder):
    folder = folder.resolve()
    raw = (folder / "exposure.js").read_bytes()
    games = cohort(raw)
    counts = Counter(
        cohort_games=len(games),
        nearby_pairs=0,
        named_pairs=0,
        completed_pairs=0,
        pairs=0,
        contacts=0,
        games=0,
        wins=0,
        pairs_without_worker_loss=0,
        workers_lost=0,
        credited=0,
        workers_lost_at_contact=0,
    )
    rows = []
    with closing(
        sqlite3.connect((folder / "decisions.sqlite").as_uri() + "?mode=ro", uri=True)
    ) as db:
        db.row_factory = sqlite3.Row
        db.execute("begin")
        for mid in sorted(games, reverse=True):
            row = defenses(db, folder, mid, games[mid], counts)
            if row:
                rows.append(row)
    return {
        "source_sha256": {"exposure.js": hashlib.sha256(raw).hexdigest()},
        "max_contact_seconds": MAX_SECONDS,
        "outcome_seconds": WINDOW / FPS,
        "counts": counts,
        "games": rows,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path, help="runtime/play/decisions")
    parser.add_argument("--out", type=Path, help="write JSON here instead of stdout")
    args = parser.parse_args()
    try:
        text = json.dumps(
            report(args.folder), sort_keys=True, indent=2, allow_nan=False
        )
        if args.out:
            args.out.write_text(text + "\n")
        else:
            print(text)
    except (ValueError, OSError, KeyError, sqlite3.Error) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
