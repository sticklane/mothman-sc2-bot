"""Inspect construction, withdrawals and follow-ons from both sides of a rush."""

import argparse
import hashlib
import math
from collections import Counter, defaultdict
from pathlib import Path

from play_review import encode, parse, save


def footprints(game, side, deaths):
    """Match tracker indices only at the exact death loop to handle recycling."""
    bases = [game["bases"][str(s)][1:] for s in (side, 3 - side)]
    events = []
    for t, owner, name, x, y, done, dead, idx in game["buildings"]:
        cause = None
        if dead is not None:
            killer = deaths.get((idx, dead))
            if killer == owner and done is None:
                cause = "likely cancel"
            elif killer == 3 - owner:
                cause = "enemy kill"
            else:
                cause = "removed"
        forward = math.dist((x, y), bases[1]) < math.dist((x, y), bases[0])
        events.append(
            {
                "t": t,
                "ours": owner == side,
                "name": name,
                "x": x,
                "y": y,
                "done": done,
                "dead": dead,
                "cause": cause,
                "forward": forward,
            }
        )
    return events


def episodes(events):
    """Group simultaneous withdrawals. Do not infer the player's intention."""
    groups = defaultdict(list)
    for b in events:
        if b["ours"] and b["forward"] and b["cause"] == "likely cancel":
            groups[b["dead"]].append(b)
    return [
        {
            "tick": t,
            "count": len(rows),
            "buildings": dict(Counter(r["name"] for r in rows)),
        }
        for t, rows in sorted(groups.items())
    ]


def scene(path, player):
    deaths = {}
    resources = []

    def observe(e):
        kind = e["_event"].split(".")[-1]
        if kind == "SUnitDiedEvent":
            deaths[e["m_unitTagIndex"], e["_gameloop"]] = e.get("m_killerPlayerId")
        if kind == "SUnitBornEvent" and e["_gameloop"] == 0:
            name = e["m_unitTypeName"].decode()
            if "MineralField" in name or "Geyser" in name:
                resources.append([e["m_x"], e["m_y"], "Geyser" in name])

    game = parse(path, on_tracker_event=observe)
    sides = [
        i + 1
        for i, name in enumerate(game["names"])
        if name.casefold() == player.casefold()
    ]
    if len(sides) != 1:
        raise ValueError(f"Need one {player} in {path}")
    side = sides[0]
    events = footprints(game, side, deaths)
    positions = [
        [t, s == side, n, x, y, i]
        for t, s, n, x, y, i in game["positions"]
        if n in ("Probe", "SCV", "Drone")
    ]
    return {
        "id": path.stem,
        "map": game["map"],
        "year": game["year"],
        "patch": game["patch"],
        "opponent": game["names"][2 - side],
        "mu": "Pv" + game["bases"][str(3 - side)][0],
        "events": events,
        "workers": positions,
        "episodes": episodes(events),
        "end": game["end"],
        "resources": resources,
        "enemy": game["bases"][str(3 - side)][1:],
    }


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("out", type=Path)
    p.add_argument("folders", nargs="+", type=Path)
    p.add_argument("--player", default="printf")
    args = p.parse_args()
    seen = set()
    rows = []
    for folder in args.folders:
        for path in sorted(folder.glob("*.SC2Replay")):
            key = hashlib.sha256(path.read_bytes()).digest()
            if key not in seen:
                rows.append(scene(path, args.player))
                seen.add(key)
    if not rows:
        p.error("No replay files")
    args.out.mkdir(parents=True, exist_ok=True)
    rows.sort(
        key=lambda g: (-g["year"], -max((e["count"] for e in g["episodes"]), default=0))
    )
    template = Path(__file__).with_suffix(".html").read_text()
    save(args.out / "construction.json", encode(rows))
    save(args.out / "construction.html", template.replace("__SCENES__", encode(rows)))
    print(len(rows), "games")


if __name__ == "__main__":
    main()
