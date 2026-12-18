"""Compare player-vision mining after a scripted expansion block."""

import argparse
import gzip
import hashlib
import json
from math import dist
from pathlib import Path

from mining_return import CARGO, GATHER, RADIUS, RETURN, local
from play_review import parse


def expansions(frames):
    """Count a fresh local pickup and return order, not a confirmed deposit."""
    if not frames or frames[0]["tick"] != 0 or len(frames[0]["halls"]) != 1:
        raise ValueError("need one starting town hall at loop zero")
    main = frames[0]["halls"][0][1:3]
    sites = {}
    gathering = {}
    for f in frames:
        tick = f["tick"]
        pending = {}
        for tag, x, y, assigned, _ in f["halls"]:
            xy = [x, y]
            if dist(xy, main) <= RADIUS:
                continue
            key = (tag, x, y)
            site = sites.setdefault(
                key, {"xy": xy, "seen": tick, "staffed": None, "returning": None}
            )
            if assigned and site["staffed"] is None:
                site["staffed"] = tick
            if site["returning"] is not None:
                continue
            patches = {p[0] for p in f["minerals"] if local(p, xy)}
            for w in f["workers"]:
                if not local(w, xy):
                    continue
                wid, _, _, ability, target, buffs = w
                if (
                    ability in GATHER
                    and target in patches
                    and not CARGO.intersection(buffs)
                ):
                    pending[wid] = key
                elif (
                    gathering.get(wid) == key
                    and ability in RETURN
                    and target == tag
                    and CARGO.intersection(buffs)
                ):
                    site["returning"] = tick
                    break
        gathering = pending
    return list(sites.values())


def builder_contacts(frames, block, end):
    """Only count SCVs sampled inside the visible, incomplete first foundation."""
    start, _, _, x, y, done, gone, _ = block
    stop = min(done or end, gone or end)
    contacts = {}
    previous = None
    for f in frames:
        tick = f["tick"]
        if not start <= tick < stop:
            continue
        site = next(
            (
                (a, b)
                for kind, a, b, _ in f["enemies"]
                if kind == 18 and (int(a), int(b)) == (x, y)
            ),
            None,
        )
        if not site:
            previous = tick
            continue
        for kind, a, b, tag in f["enemies"]:
            if kind != 45 or max(abs(a - site[0]), abs(b - site[1])) > 2.5:
                continue
            contact = contacts.setdefault(
                tag, {"tag": tag, "seen": tick, "first_run_end": tick, "attack": None}
            )
            if contact["first_run_end"] == previous:
                contact["first_run_end"] = tick
            if contact["attack"] is None and any(
                w[3] in (23, 24, 25, 3674) and w[4] == tag for w in f["workers"]
            ):
                contact["attack"] = tick
        previous = tick
    return list(contacts.values())


def review(folder, mid):
    with gzip.open(folder / "out" / f"{mid}.json.gz") as stream:
        capture = json.load(stream)
    replay = folder / "in" / f"{mid}.SC2Replay"
    sha = hashlib.sha256(replay.read_bytes()).hexdigest()
    job = capture["game"]
    if job["mid"] != mid or job["sha"] != sha or job["side"] not in (1, 2):
        raise ValueError("wrong replay or player")
    g = parse(replay)
    side = job["side"]
    frames = capture["frames"]
    ticks = [f["tick"] for f in frames]
    if not ticks or ticks != job["sample_ticks"] or ticks != sorted(set(ticks)):
        raise ValueError("incomplete or unordered observations")
    if capture["build"] != g["build"] or ticks[-1] >= g["end"]:
        raise ValueError("inconsistent replay build or duration")
    blocks = [
        b
        for b in g["buildings"]
        if b[0] and b[1] == 3 - side and b[2] == "CommandCenter"
    ]
    if not blocks:
        raise ValueError("expected scripted enemy Command Center after spawn")
    start, _, _, x, y, done, gone, _ = blocks[0]
    # A scout can lose vision within a single bot step. A coarse trace
    # missed all six loops of initial contact in a real Terran drill.
    if not set(range(start, min(start + 23, g["end"]))).issubset(ticks):
        raise ValueError("capture every loop for the first game second of construction")
    # The fixture places the foundation on the pad. Never infer a natural
    # from distance to a main in an unscripted replay.
    fixture = {
        "players": g["names"],
        "opponent_sha": hashlib.sha256(
            (folder / "fixture.py").read_bytes()
        ).hexdigest(),
        "side": side,
        "bases": g["bases"],
        "map": capture["map_sha256"],
        "build": g["build"],
        "end": g["end"],
        "block": [start, x, y],
    }
    nearby = [
        t
        for t, s, kind, a, b, *_ in g["kills"]
        if s == 3 - side
        and kind == "SCV"
        and start <= t <= (gone or g["end"])
        and dist((a, b), (x, y)) <= 4
    ]
    return (
        fixture,
        ticks,
        {
            "sha": sha,
            "opening": [
                [t, kind, a, b]
                for t, owner, kind, a, b, *_ in g["buildings"]
                if owner == side and t > 0
            ][:8],
            "builders": builder_contacts(frames, blocks[0], g["end"]),
            "later_attempts": [b[:7] for b in blocks[1:]],
            "completed": done,
            "removed": gone,
            "nearby_scv_losses": nearby,
            "expansions": expansions(frames),
        },
    )


def pair(before, after, mid):
    fixture, ticks, a = review(before, mid)
    other, samples, b = review(after, mid)
    if fixture != other or ticks != samples or a["sha"] == b["sha"]:
        raise ValueError("need distinct replays with the same fixture and observations")
    return {"fixture": fixture, "observed_until": ticks[-1], "before": a, "after": b}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("ids", type=int, nargs="+")
    args = parser.parse_args()
    if len(set(args.ids)) != len(args.ids):
        parser.error("duplicate match id")
    print(
        json.dumps([pair(args.before, args.after, mid) for mid in args.ids], indent=2)
    )
