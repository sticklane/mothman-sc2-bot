"""Follow original mineral workers when two distinct bases come under attack."""

import argparse
import gzip
import json
from collections import Counter
from math import dist
from pathlib import Path

from observe_workers import POST, PRE, STEP

GATHER = {295, 298, 1183, 3666}
RETURN = {296, 299, 1184, 3667}
CARGO = {271, 272}
RADIUS = 11


def mineral_order(worker, minerals):
    return (worker[3] in GATHER and worker[4] in minerals) or (
        worker[3] in RETURN and bool(CARGO.intersection(worker[5]))
    )


def local(worker, point):
    return dist(worker[1:3], point) <= RADIUS


def workers_at_contact(frames, site):
    """Require mineral evidence before contact and a Move near the same hall."""
    tick, xy = site["tick"], site["xy"]
    origin = set()
    moves = {}
    for f in frames:
        offset = f["tick"] - tick
        if not -PRE <= offset <= PRE:
            continue
        minerals = {m[0] for m in f["minerals"]}
        for w in f["workers"]:
            if not local(w, xy):
                continue
            if offset < -PRE // 2 and mineral_order(w, minerals):
                origin.add(w[0])
            if offset >= -PRE // 2 and w[0] in origin and w[3] == 16:
                moves.setdefault(w[0], f["tick"])
    return moves


def track(frames, site, tag, start):
    """Censor gaps. A missing Drone may be building. Never infer a death."""
    arrival = resumed = carried = released = None
    previous = None
    longest = 0
    idle_since = None
    seen_empty = False
    for f in frames:
        t = f["tick"]
        if t < start:
            continue
        if t > site["tick"] + POST or (previous is not None and t - previous > STEP):
            break
        w = next((u for u in f["workers"] if u[0] == tag), None)
        if w is None:
            break
        halls = [h for h in f["halls"] if local(w, h[1:3])]
        if (
            arrival is None
            and not local(w, site["xy"])
            and any(dist(h[1:3], site["xy"]) > RADIUS for h in halls)
        ):
            arrival = t
        if arrival is not None:
            if resumed is None and mineral_order(w, {m[0] for m in f["minerals"]}):
                resumed = t
            # A return can carry cargo from the old line. Require a new
            # pickup after arrival to avoid credit for that cargo.
            cargo = bool(CARGO.intersection(w[5]))
            if not cargo:
                if carried is not None and released is None and halls:
                    released = t
                seen_empty = True
            elif seen_empty and carried is None:
                carried = t
            if (
                w[3] == 0
                and halls
                and all(dist(w[1:3], e[1:3]) > 15 for e in f["enemies"])
            ):
                if idle_since is None:
                    idle_since = t
                longest = max(longest, t - idle_since)
            else:
                idle_since = None
        previous = t
    return {
        "tag": tag,
        "move": start,
        "arrived": arrival,
        "mineral_order": resumed,
        "pickup": carried,
        "cargo_cleared_near_hall": released,
        "longest_local_idle_without_nearby_enemy_loops": longest,
        "last": previous,
    }


def review(data):
    game = data["game"]
    frames = data["frames"]
    clock = [f["tick"] for f in frames]
    if clock != sorted(set(clock)):
        raise ValueError("unordered observations")
    for site in game["contacts"]:
        tick = site["tick"]
        if tick not in clock:
            raise ValueError(f"missing contact in {game['mid']} at {tick}")
        moves = workers_at_contact(frames, site)
        workers = [
            track(frames, site, tag, start) for tag, start in sorted(moves.items())
        ]
        yield {
            "mid": game["mid"],
            "entry": game["entry"],
            "result": game["result"],
            "side": game["side"],
            "sha": game["sha"],
            "seq": site["seq"],
            "tick": tick,
            "xy": site["xy"],
            "workers": workers,
        }


def summary(contacts):
    counts = Counter(
        contacts=len(contacts),
        games=len({c["mid"] for c in contacts}),
        moved=0,
        arrived=0,
        cargo_cleared_near_hall=0,
        idle_10s=0,
        mineral_order_by_10s=0,
        censored_before_10s=0,
        no_mineral_order_by_10s=0,
    )
    for site in contacts:
        for w in site["workers"]:
            counts["moved"] += 1
            arrival = w["arrived"]
            if arrival is None:
                continue
            counts["arrived"] += 1
            counts["cargo_cleared_near_hall"] += int(
                w["cargo_cleared_near_hall"] is not None
            )
            counts["idle_10s"] += int(
                w["longest_local_idle_without_nearby_enemy_loops"] >= PRE
            )
            if w["mineral_order"] is not None and w["mineral_order"] <= arrival + PRE:
                counts["mineral_order_by_10s"] += 1
            elif w["last"] < arrival + PRE:
                counts["censored_before_10s"] += 1
            else:
                counts["no_mineral_order_by_10s"] += 1
    return dict(counts)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("directory", type=Path)
    p.add_argument(
        "study", type=Path, help="study or staged directory with contacts.json"
    )
    args = p.parse_args()
    contacts = []
    for game in json.loads((args.study / "contacts.json").read_text())["games"]:
        path = args.directory / f"{game['mid']}.json.gz"
        with gzip.open(path) as stream:
            data = json.load(stream)
        if data["game"] != game:
            raise ValueError(f"capture differs from requested study: {path}")
        contacts.extend(review(data))
    if not contacts:
        raise ValueError("no captured contacts")
    print(json.dumps({"counts": summary(contacts), "contacts": contacts}, indent=2))


if __name__ == "__main__":
    main()
