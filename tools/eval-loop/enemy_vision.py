"""Causal feature extraction for a single SC2 player, with fog enabled."""

import argparse
import gzip
import json
import sqlite3
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from contextlib import closing
from functools import lru_cache, partial
from pathlib import Path

from enemy_labels import labels
from maxout_mechanics import _tracker_data, clean
from maxout_roster import BUILDING_NAMES, UNIT_NAMES, canonical
from native_opening import sha256
from play_review import HALLS
from situations import RADIUS

STEP = 336  # 15 seconds on Faster


@lru_cache(maxsize=512)
def unit_type(raw):
    name = canonical(raw)
    return (
        name if name in UNIT_NAMES or name in BUILDING_NAMES or name == "MULE" else None
    )


def worker_positions(workers, halls):
    """Use the nearest observed landed town hall within the shared base radius."""
    counts = Counter()
    for x, y in workers:
        distance, owner = min(
            (((x - hx) ** 2 + (y - hy) ** 2, side) for side, hx, hy in halls),
            default=(float("inf"), None),
        )
        where = ("our_base", "their_base")[owner] if distance <= RADIUS**2 else "away"
        counts[where] += 1
    return counts


def observations(frames):
    """Yield sparse snapshots. Tags never leave the observer or index features."""
    last, peak, seen, newly = {}, Counter(), {}, Counter()
    prior = -16
    nearby = Counter()
    for frame in frames:
        tick = frame["tick"]
        if tick != prior + 16:
            raise ValueError("missing or out-of-order player observation")
        prior = tick
        visible, own = Counter(), Counter()
        workers, halls = [], []
        sample = tick > 0 and tick % STEP == 0
        for u in frame["units"]:
            if not u[1]:
                if u[2] in HALLS and not u[6] and u[7]:
                    halls.append((0, u[3], u[4]))
                if sample and (name := unit_type(u[2])):
                    # "building" means still in progress. Field 7 is completion.
                    own[("own/" if u[7] else "building/") + name] += 1
                continue
            # Never identify sensor blips or unconfirmed cloaked units.
            if u[11] or u[10] not in (2, 3):
                continue
            name = unit_type(u[2])
            if not name:
                continue
            if name in ("Drone", "Probe", "SCV"):
                workers.append((u[3], u[4]))
            elif name in HALLS and not u[6] and u[7]:
                halls.append((1, u[3], u[4]))
            if seen.get(u[0]) != name:
                newly[name] += 1
                seen[u[0]] = name
            visible[name] += 1
            last[name] = tick
        for name, n in visible.items():
            peak[name] = max(peak[name], n)
        here = worker_positions(workers, halls) if workers else {}
        for place, count in here.items():
            nearby[place] = max(nearby[place], count)
        if sample:
            x = {"seconds": tick * 5 / 112, **own}
            for place, count in nearby.items():
                x["workers15/" + place] = count
                if place in here:
                    x["workers/" + place] = here[place]
            for name, time in last.items():
                x["age/" + name] = 1 + (tick - time) / 22.4
                x["peak/" + name] = peak[name]
            for counts, prefix in [(visible, "visible/"), (newly, "new/")]:
                for name, count in counts.items():
                    x[prefix + name] = count
            yield tick, x
            newly.clear()
            nearby.clear()


def capture(root, pin):
    mid = pin["mid"]
    path = root / "in" / (mid + ".SC2Replay")
    if sha256(path) != pin["sha"]:
        raise ValueError(f"mispaired capture {mid}")
    header, _, _, players, events = _tracker_data(path)
    observer = pin["side"]
    if observer not in (1, 2) or clean(players[observer - 1]["m_name"]) != pin["name"]:
        raise ValueError(f"observer mismatch {mid}")
    opponent = clean(players[2 - observer]["m_name"])
    if opponent.casefold().startswith(("mothman", "microdummy")):
        return None
    with gzip.open(root / "out" / (mid + ".json.gz")) as f:
        content = json.load(f)
    game = content["game"]
    if (
        any(game[key] != pin[key] for key in ("sha", "side", "mid", "end"))
        or not game["capture_forces"]
        or not game["capture_pairs"]
        or header["m_elapsedGameLoops"] != pin["end"]
        or header["m_version"]["m_baseBuild"] != content["build"]
    ):
        raise ValueError(f"unverified view {mid}")
    features = list(observations(content["frames"]))
    if not features:
        return None
    # Determine target availability using only the replay duration. Never feed
    # it, the trace identifier, player names or omniscient events into the model.
    ticks = list(range(STEP, min(pin["end"], features[-1][0] + 4 * STEP) + 1, STEP))
    return {
        **pin,
        "features": features,
        "opponent": opponent,
        "targets": labels(events, 3 - observer, ticks),
    }


def select(root, manifests, count, archive=None):
    # Exclude every held game by digest, even when its other perspective exists.
    held = {}
    for path in manifests:
        for s in path.read_text().splitlines():
            r = json.loads(s)
            held[r["sha"]] = r
    queue = json.loads((root / "in/queue.json").read_text())
    available = {p.name for p in (root / "out").iterdir()}
    counts = Counter(r["sha"] for r in queue)
    extra = set()
    if archive:
        with closing(
            sqlite3.connect(archive.resolve().as_uri() + "?mode=ro", uri=True)
        ) as db:
            extra = {
                row[0]
                for row in db.execute(
                    "SELECT DISTINCT sha FROM files WHERE path LIKE '%/replay-review-%' OR path LIKE '%/mothman_corpus/%'"
                )
            }
    result = []
    for r in sorted(queue, key=lambda g: g["sha"]):
        if r["mid"] + ".json.gz" not in available or not r["name"].startswith(
            "Mothman-"
        ):
            continue
        if r["sha"] in held:
            if r["side"] != held[r["sha"]]["side"]:
                continue
            if "id" in held[r["sha"]]:
                r = dict(r, id=held[r["sha"]]["id"])
            split = "test"
        else:
            # Staging records both sides of internal matches. Discard those.
            if (
                counts[r["sha"]] != 1
                or r["end"] < 2 * STEP
                or (count <= 0 and r["sha"] not in extra)
            ):
                continue
            count -= 1
            split = "validation" if int(r["sha"][-8:], 16) % 8 == 0 else "train"
        result.append(dict(r, split=split))
    if len({g["sha"] for g in result}) != len(result):
        raise ValueError("repeated game in opponent split")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("output", type=Path)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--ladder", type=Path, nargs="+")
    source.add_argument(
        "--pins", type=Path, help="repeat a saved set of observers and splits"
    )
    parser.add_argument("--count", type=int, default=2400)
    parser.add_argument(
        "--archive",
        type=Path,
        help="also include historical Arena review and Mothman corpus captures",
    )
    parser.add_argument("--jobs", type=int, default=6)
    args = parser.parse_args()
    if args.pins:
        items = json.loads(args.pins.read_text())
        if len({row["sha"] for row in items}) != len(items):
            raise ValueError("duplicate replay in observer list")
        if any(
            row["mid"] != f"{row['sha']}-{row['side']}"
            or len(row["sha"]) != 64
            or any(c not in "0123456789abcdef" for c in row["sha"])
            or row["side"] not in (1, 2)
            or row["split"] not in ("train", "validation", "test")
            for row in items
        ):
            raise ValueError("invalid observer pin")
    else:
        items = select(args.root, args.ladder, args.count, args.archive)
    args.output.with_suffix(".pins.json").write_text(json.dumps(items) + "\n")
    print(Counter(row["split"] for row in items), flush=True)
    with ProcessPoolExecutor(args.jobs) as pool, args.output.open("w") as f:
        for i, row in enumerate(
            pool.map(partial(capture, args.root), items, chunksize=2), 1
        ):
            if row is not None:
                print(json.dumps(row, separators=(",", ":")), file=f)
            if i % 200 == 0:
                print(i, flush=True)


if __name__ == "__main__":
    main()
