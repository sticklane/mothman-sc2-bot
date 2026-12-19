"""Follow worker encounters from visible deployment, including uneventful ones."""

import argparse
import gzip
import json
import math
import shutil
from collections import Counter
from pathlib import Path

from clips import WORKERS
from interactions import form
from observe_workers import BUILD
from pair_vision import visible
from play_review import save
from replay_archive import OUTPUT, load

MINE = "WidowMineBurrowed"
STEP = 8
POST = 224
PRE = 24


def samples(index, side, end):
    """Use every opposing deployment. No kill, proximity or visibility requirement."""
    starts = {
        t
        for owner, born, name, _, _, _, changes in index["units"].values()
        if owner == 3 - side
        for t, kind in [(born, name), *changes]
        if kind == MINE
    }
    return sorted(
        {
            tick
            for t in starts
            for tick in range(
                max(0, (t - PRE) // STEP * STEP), min(t + POST, end), STEP
            )
        }
    )


def stage(folder, study, opponent):
    paths = json.loads((study / "ownpaths.json").read_text())
    games = []
    for sha, path in paths.items():
        meta = load(OUTPUT, sha)
        if meta["names"].count(opponent) != 1:
            continue
        side = 2 - meta["names"].index(opponent)
        if not meta["names"][side - 1].startswith("Mothman-"):
            continue
        index = json.loads((study / "local" / f"{sha}.json").read_text())
        if index["build"] != BUILD or meta["build"] != BUILD:
            raise ValueError(f"wrong engine for {path}")
        ticks = samples(index, side, meta["end"])
        if ticks:
            games.append(
                {
                    "mid": int(Path(path).stem),
                    "sha": sha,
                    "side": side,
                    "capture_forces": True,
                    "capture_pairs": True,
                    "sample_ticks": ticks,
                }
            )
    if not games or len({g["mid"] for g in games}) != len(games):
        raise ValueError("need distinct games with opposing mine deployments")
    dest = folder / "in"
    dest.mkdir(parents=True)
    (folder / "out").mkdir()
    shutil.copy(Path(__file__).with_name("observe_workers.py"), dest)
    for game in games:
        shutil.copy(paths[game["sha"]], dest / f"{game['mid']}.SC2Replay")
        print(game["mid"], len(game["sample_ticks"]))
    save(dest / "contacts.json", json.dumps({"games": games}))


# Ranges in lib/sc2-game-constants.rkt for this build. Center distances are
# exposure proxies. They cannot tell us if a mine is loaded or has a lock.
REACH = 5.0
SPLASH = 1.75
FOLLOW = 48
ATTACK = {23, 24, 25, 3674}
MINING = {166, 167, 295, 296, 298, 299, 1183, 1184, 3666, 3667}


def distance(a, b):
    return math.dist(a[3:5], b[3:5])


def command(w, threats, units):
    if not w[14]:
        return "idle", None
    ability, tag = w[14][0]
    target = tag & 0xFFFFFFFF if tag else None
    if ability in ATTACK:
        if target in threats:
            return "attack threat", target
        if (
            target is not None
            and visible(units.get(target))
            and units[target][2] == MINE
        ):
            return "attack other mine", target
        return "other attack", target
    if ability in MINING:
        return "mining", target
    return ("move" if ability == 16 else "other"), target


def frame_units(raw):
    units = {u[0] & 0xFFFFFFFF: u for u in raw}
    if len(units) != len(raw):
        raise ValueError("ambiguous unit tag")
    return units


def follow(row, frames, deaths, step):
    start, worker = row["tick"], row["worker"]
    end = start + FOLLOW
    # Require the same opportunity for follow-up even when a kill is known.
    if any(t not in frames for t in range(start, end + 1, step)):
        return {"outcome": "partial"}
    after = frames[end].get(worker)
    death = deaths.get(worker)
    if death and start < death[0] <= end:
        if after:
            raise ValueError("worker still present after credited death")
        return {
            "outcome": "killed",
            "loop": death[0],
            "killer": death[1],
            "same_mine": death[1] in row["threats"],
        }
    if not after or after[1] or after[2] not in WORKERS:
        return {"outcome": "unknown"}
    orders = after[14]
    return {
        "outcome": "alive",
        "mining": bool(orders and orders[0][0] in MINING),
        "hp_change": after[8] - row["hp"],
        "outside": all(
            math.dist(after[3:5], pos) > REACH for pos in row["threats"].values()
        ),
    }


def encounters(raw, index, side, step):
    """An episode starts on the first visible in-range frame, even without a shot."""
    if step <= 0 or FOLLOW % step:
        raise ValueError("step must divide follow-up period")
    units_by_tag = {int(k): v for k, v in index["units"].items()}
    deaths = {
        b: (tick, a)
        for tick, kind, p, a, b, *_ in index["events"]
        if kind == "kill" and p == 3 - side
    }
    frames = {r["tick"]: frame_units(r["units"]) for r in raw}
    prior = set()
    seen = set()
    for tick, units in sorted(frames.items()):
        old = frames.get(tick - step)
        if old is None:
            prior.clear()
        mines = {i: u for i, u in units.items() if u[1] and u[2] == MINE and visible(u)}
        workers = {i: u for i, u in units.items() if not u[1] and u[2] in WORKERS}
        current = set()
        for i, w in workers.items():
            threats = {j: m[3:5] for j, m in mines.items() if distance(w, m) <= REACH}
            if not threats:
                continue
            current.add(i)
            if i in prior:
                continue
            nearest = min(threats, key=lambda j: distance(w, mines[j]))
            earlier = old and i in old and visible(old.get(nearest))
            cmd, target = command(w, threats, units)
            row = {
                "tick": tick,
                "worker": i,
                "type": w[2],
                "xy": w[3:5],
                "hp": w[8],
                "first": i not in seen,
                "threats": threats,
                "entry": "gap"
                if old is None
                else "crossing"
                if earlier and old[nearest][2] == MINE
                else "appeared",
                "previous_range": round(distance(old[i], old[nearest]), 2)
                if earlier
                else None,
                "range": round(distance(w, mines[nearest]), 2),
                "neighbors": sum(
                    i != k and distance(w, other) <= SPLASH
                    for k, other in workers.items()
                ),
                "order": cmd,
                "target": target,
            }
            # Keep the local roster as context. Presence is not proof of firing.
            row["enemy"] = Counter(
                u[2]
                for u in units.values()
                if u[1] and visible(u) and distance(w, u) <= 11
            )
            row["allies"] = Counter(
                u[2] for u in units.values() if not u[1] and distance(w, u) <= 11
            )
            row.update(follow(row, frames, deaths, step))
            if row["outcome"] == "killed":
                attacker = units_by_tag.get(row["killer"])
                row["killer_type"] = form(attacker, row["loop"]) if attacker else None
            yield row
            seen.add(i)
        prior = current


def review(folder, study):
    paths = json.loads((study / "ownpaths.json").read_text())
    for g in json.loads((folder / "in/contacts.json").read_text())["games"]:
        with gzip.open(folder / "out" / f"{g['mid']}.json.gz") as stream:
            doc = json.load(stream)
        index = json.loads((study / "local" / (g["sha"] + ".json")).read_text())
        meta = load(OUTPUT, g["sha"])
        frames = doc["frames"]
        if (
            doc["game"] != g
            or doc["build"] != BUILD
            or index["build"] != BUILD
            or g["side"] not in (1, 2)
            or not g.get("capture_pairs")
            or not g.get("capture_forces")
            or meta["build"] != BUILD
            or Path(paths[g["sha"]]).stem != str(g["mid"])
            or not meta["names"][g["side"] - 1].startswith("Mothman-")
            or [r["tick"] for r in frames] != g["sample_ticks"]
            or g["sample_ticks"] != samples(index, g["side"], meta["end"])
        ):
            raise ValueError(f"incomplete or mismatched observations for {g['mid']}")
        yield {
            "mid": g["mid"],
            "sha": g["sha"],
            "bot": meta["names"][g["side"] - 1],
            "opponent": meta["names"][2 - g["side"]],
            "result": {1: "Win", 2: "Loss", 3: "Tie"}.get(
                meta["result"][g["side"] - 1], "Unknown"
            ),
            "encounters": list(encounters(frames, index, g["side"], STEP)),
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument(
        "study", type=Path, help="directory containing the ladder pair index"
    )
    parser.add_argument("--stage", metavar="OPPONENT")
    args = parser.parse_args()
    if args.stage:
        stage(args.folder, args.study, args.stage)
        return
    games = list(review(args.folder, args.study))
    save(args.folder / "exposure.json", json.dumps(games))
    first = [e for game in games for e in game["encounters"] if e["first"]]
    print(
        len(games),
        "games",
        len(first),
        "workers",
        dict(Counter(e["outcome"] for e in first)),
    )


if __name__ == "__main__":
    main()
