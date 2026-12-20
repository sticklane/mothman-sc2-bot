"""Check who could help when a visible ground force reaches a mining line."""

import argparse
import gzip
import json
import math
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from clips import WORKERS
from mine_exposure import MINING
from mine_fights import ROSTER
from observe_workers import BUILD
from pair_audit import STEP, active, indexed_frames, opening_stop
from pair_vision import visible
from play_review import FLYING_HALLS, HALLS, save

# Restrict comparisons to known ground weapons. Report the full local roster
# separately so an unclassified unit cannot silently become a training label.
MOBILE = set().union(*ROSTER.values()) | {
    "Cyclone",
    "HellionTank",
    "SiegeTank",
    "SiegeTankSieged",
    "Thor",
    "ThorAP",
    "Ghost",
    "Colossus",
    "DarkTemplar",
    "Sentry",
    "Archon",
    "Ravager",
    "Ultralisk",
    "Baneling",
    "LurkerMPBurrowed",
}
WINDOW = 448
RADIUS = 15
FOLLOW_UP = (WINDOW, WINDOW + WINDOW // 2, 2 * WINDOW)


def near(u, hall):
    return math.dist(u[3:5], hall[3:5]) <= RADIUS


def worker_state(frame, i, tag):
    w = frame.get(i)
    if not w or w[0] != tag or w[1] or w[2] not in WORKERS:
        return "missing"
    if not w[14]:
        return "idle"
    return "mining" if w[14][0][0] in MINING else "other"


def recovery(frames, tick, workers, stop):
    """Follow workers mining one sample before contact, including quiet recoveries."""
    before = frames.get(tick - STEP)
    if before is None:
        return None
    miners = {
        i: frames[tick][i][0]
        for i in workers
        if worker_state(before, i, frames[tick][i][0]) == "mining"
    }
    probes = {}
    for dt in FOLLOW_UP:
        t = tick + dt
        if t > stop or t not in frames:
            continue
        probes[dt] = {i: worker_state(frames[t], i, tag) for i, tag in miners.items()}
    return {"miners": list(miners), "probes": probes}


def history(frames, tick, hall, attack, workers, deaths, stop):
    """Trace the visitors backwards under vision. Keep outcomes separate."""
    key = hall[0] & 0xFFFFFFFF
    tags = {u[0] & 0xFFFFFFFF for u in attack}
    sighting = None
    for t in range(max(0, tick - WINDOW), tick, STEP):
        frame = frames.get(t, {})
        base = frame.get(key)
        if not (
            base
            and base[0] == hall[0]
            and base[7]
            and not base[6]
            and base[3:5] == hall[3:5]
        ):
            continue
        # Match the 38-tile home perimeter already used by perception.
        seen = sorted(
            i
            for i in tags
            if (u := frame.get(i))
            and u[1]
            and visible(u)
            and u[2] in MOBILE
            and u[7]
            and math.dist(u[3:5], hall[3:5]) <= 38
        )
        if len(seen) >= 2:
            sighting = {"tick": t, "tags": seen}
            break
    end = tick + WINDOW
    after = frames.get(end) if end <= stop else None
    observed = {
        i: w
        for i in workers
        if after is not None and (w := after.get(i)) and not w[1] and w[2] in WORKERS
    }
    return {
        "observed_workers": list(observed) if after is not None else None,
        "prior_pair": sighting,
        "recovery": recovery(frames, tick, workers, stop),
        "hall_lost": tick < deaths.get(key, -1) <= end if end <= stop else None,
        "mining": [i for i, w in observed.items() if w[14] and w[14][0][0] in MINING]
        if after is not None
        else None,
    }


def contacts(frames, deaths, stop):
    """Start a new visit after a quiet window. Never select on a future kill."""
    last = {}
    for tick, frame in frames.items():
        if tick >= stop:
            break
        raid = [
            u for u in frame.values() if u[1] and u[2] in MOBILE and u[7] and visible(u)
        ]
        if len(raid) < 3:
            continue
        halls = [
            h
            for h in frame.values()
            if not h[1] and h[2] in HALLS - FLYING_HALLS and h[7]
        ]
        threats = {h[0]: [u for u in raid if near(u, h)] for h in halls}
        for h in halls:
            tag = h[0]
            attack = threats[tag]
            if len(attack) < 3:
                continue
            if tag in last and tick - last[tag] <= WINDOW:
                last[tag] = tick
                continue
            workers = [
                i
                for i, u in frame.items()
                if not u[1]
                and u[2] in WORKERS
                and near(u, h)
                and min(halls, key=lambda b: (math.dist(b[3:5], u[3:5]), b[0]))[0]
                == tag
            ]
            if not workers:
                continue
            last[tag] = tick
            army = [
                u
                for u in frame.values()
                if not u[1] and u[2] in MOBILE and u[7] and visible(u)
            ]
            local = [u for u in army if near(u, h)]
            elsewhere = [u for u in army if not near(u, h)]
            # An attack order on a visible target elsewhere is stronger
            # evidence of competing demands than distance alone.
            away = {u[0] & 0xFFFFFFFF for u in elsewhere}
            engagements = [
                [i, j]
                for i, j, _ in active(frame)
                if i in away and not near(frame[j], h)
            ]
            parallel = any(
                len(threats[b[0]]) >= 3 and math.dist(h[3:5], b[3:5]) > 2 * RADIUS
                for b in halls
            )
            yield {
                "tick": tick,
                **history(frames, tick, h, attack, workers, deaths, stop),
                "hall": tag & 0xFFFFFFFF,
                "halls": len(halls),
                "parallel": parallel,
                "xy": h[3:5],
                "workers": workers,
                "attack": Counter(u[2] for u in attack),
                "local": Counter(u[2] for u in local),
                "elsewhere": Counter(u[2] for u in elsewhere),
                "away_attacks": engagements,
                "distance": min(
                    (math.dist(u[3:5], h[3:5]) for u in elsewhere), default=None
                ),
                "nearby": [
                    [i, u[1], u[2]]
                    for i, u in frame.items()
                    if visible(u) and near(u, h)
                ],
                "lost": [
                    i for i in workers if tick < deaths.get(i, -1) <= tick + WINDOW
                ]
                if tick + WINDOW <= stop
                else None,
            }


def opening(task):
    work, game = task
    with gzip.open(work / "out" / f"{game['mid']}.json.gz") as f:
        capture = json.load(f)
    data = json.loads((work / "local" / (game["sha"] + ".json")).read_text())
    if capture["game"] != game or capture["build"] != BUILD or data["build"] != BUILD:
        raise ValueError("observation mismatch")
    frames = indexed_frames(capture["frames"])
    deaths = {
        e[4]: e[0] for e in data["events"] if e[1] == "kill" and e[2] != game["side"]
    }
    stop = opening_stop(frames, game["end"])
    return {
        "mid": game["mid"],
        "sha": game["sha"],
        "name": game["name"],
        "enemy": game["enemy"],
        "map": game["map"],
        "outcome": game["outcome"],
        "side": game["side"],
        "stop": stop,
        "contacts": list(contacts(frames, deaths, stop)),
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("study", type=Path)
    parser.add_argument("--workers", type=int, default=3)
    args = parser.parse_args()
    games = json.loads((args.study / "in/contacts.json").read_text())["games"]
    if len({g["sha"] for g in games}) != len(games):
        parser.error("duplicate replay")
    with ProcessPoolExecutor(args.workers) as pool:
        rows = list(pool.map(opening, ((args.study, g) for g in games)))
    payload = json.dumps(rows, separators=(",", ":"))
    save(args.study / "line-support.json", payload)
    template = Path(__file__).with_suffix(".html").read_text()
    save(
        args.study / "line-support.html",
        template.replace("/*data*/", payload.replace("<", r"\u003c")),
    )
