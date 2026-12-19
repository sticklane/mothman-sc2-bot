"""Replay the lead-up to credited deaths under the victim's player vision."""

import argparse
import gzip
import json
import shutil
from pathlib import Path

from interactions import windows
from observe_workers import BUILD
from play_review import save

# Sample every four game loops over ten seconds of game time.
LOOKBACK = 224
STEP = 4


def history(t):
    return range(max(t - LOOKBACK, t % STEP), t, STEP)


def cases(data, side, source, targets):
    return [
        e
        for e in windows(data, 11)
        if e["side"] != side
        and e["kind"] == "kill"
        and e["source"] == source
        and e["target"] in targets
    ]


def visible(u):
    return u is not None and u[10] != 1 and not u[11]


def describe_order(ability, raw_target, by_tag, attacker):
    if not raw_target:
        return [ability, "no unit", None, None]
    tag = raw_target & 0xFFFFFFFF
    target = by_tag.get(tag)
    return [
        ability,
        "attacker" if tag == attacker else "other unit",
        tag,
        target[2] if visible(target) else None,
    ]


def leadup(e, frames, *, samples=None, include_contact=False):
    """Include the contact frame only for observations with both units alive."""
    attacker, victim = e["tags"]
    points = []
    victim_seen = False
    if samples is None:
        samples = history(e["loop"])
        if include_contact:
            samples = [*samples, e["loop"]]
    for t in samples:
        if not e["loop"] - LOOKBACK <= t < e["loop"] + int(include_contact):
            raise ValueError("invalid pre-impact sample")
        # The SC2 API includes a high word for the game instance. The low
        # word contains the full unit index and recycle bits from the tracker.
        by_tag = {u[0] & 0xFFFFFFFF: u for u in frames[t]}
        if len(by_tag) != len(frames[t]):
            raise ValueError("ambiguous unit identity")
        a = by_tag.get(attacker)
        b = by_tag.get(victim)
        if not b or b[1]:
            continue
        if b[2] == e["target"]:
            victim_seen = True
        shared = visible(a) and a[1]
        points.append(
            [
                e["loop"] - t,
                a[2] if shared else None,
                round(a[3], 2) if shared else None,
                round(a[4], 2) if shared else None,
                round(b[3], 2),
                round(b[4], 2),
                [
                    describe_order(ability, target, by_tag, attacker)
                    for ability, target in b[14]
                ],
            ]
        )
    if not victim_seen:
        raise ValueError(f"missing victim {victim} before {e['loop']}")
    return points


def review(work, source, targets):
    result = []
    for meta in json.loads((work / "in/contacts.json").read_text())["games"]:
        mid = meta["mid"]
        with gzip.open(work / "out" / f"{mid}.json.gz") as stream:
            doc = json.load(stream)
        if meta != doc["game"] or doc["build"] != BUILD:
            raise ValueError(f"wrong replay for {mid}")
        frames = {r["tick"]: r["units"] for r in doc["frames"]}
        if sorted(frames) != meta["sample_ticks"]:
            raise ValueError(f"incomplete capture for {mid}")
        data = json.loads((work / "local" / (meta["sha"] + ".json")).read_text())
        rows = cases(data, meta["side"], source, targets)
        for e in rows:
            e["mid"] = mid
            e["leadup"] = leadup(e, frames)
        print(
            mid,
            len(rows),
            "losses,",
            sum(any(pt[1] for pt in e["leadup"]) for e in rows),
            "with both units observed before impact",
        )
        result.extend(rows)
    save(work / "sight.json", json.dumps(result))


def stage(work, source, targets, mids):
    paths = json.loads((work / "ownpaths.json").read_text())
    games = []
    for key, path in paths.items():
        if Path(path).stem not in mids:
            continue
        data = json.loads((work / "local" / (key + ".json")).read_text())
        if data["build"] != BUILD:
            raise ValueError("unsupported replay build")
        for side in (1, 2):
            rows = cases(data, side, source, targets)
            if rows:
                ticks = sorted({t for e in rows for t in history(e["loop"])})
                games.append(
                    {
                        "mid": int(Path(path).stem),
                        "sha": key,
                        "side": side,
                        "capture_forces": True,
                        "capture_pairs": True,
                        "sample_ticks": ticks,
                    }
                )
    if len(games) != len(mids) or {str(g["mid"]) for g in games} != set(mids):
        raise ValueError(
            "need exactly one victim side with matching interactions per game"
        )
    dest = work / "in"
    dest.mkdir()
    (work / "out").mkdir()
    shutil.copy(Path(__file__).with_name("observe_workers.py"), dest)
    for game in games:
        shutil.copy(paths[game["sha"]], dest)
    save(dest / "contacts.json", json.dumps({"games": games}))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--source", default="WidowMineBurrowed")
    parser.add_argument("--targets", nargs="+", default=["SCV", "Probe", "Drone"])
    parser.add_argument("--stage", nargs="+")
    args = parser.parse_args()
    if args.stage:
        stage(args.folder, args.source, args.targets, args.stage)
    else:
        review(args.folder, args.source, args.targets)
