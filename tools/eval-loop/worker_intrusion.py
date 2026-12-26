"""Worker harassment and mass attacks before the first defender in 5232911, 5232912 and 5237603."""

import argparse
from functools import partial

from front_drill import checked_front, run_cases

HOME = [38.5, 141.5]
APPROACHES = {"line": -8, "main": -4, "side": 6}
CASES = ["drone", "near", "probe", "pair", "pass", "scv", *APPROACHES]
WORKERS = {45, 84, 104}


def scenario(case):
    wave = {
        "tick": 1120,
        "dx": -3 if case == "near" else 2,
        "dy": 5,
        "count": 2 if case == "pair" else 1,
        "kind": {"probe": 84, "scv": 45}.get(case, 104),
        "ally": False,
    }
    spec = {
        "home": HOME,
        "natural": [37.5, 147.5],
        "focus": case != "pass",
        "advance": True,
        "front": [wave],
        "waves": [],
    }
    if case == "pass":
        spec["withdraw"] = [64.5, 124.5]
    if case in APPROACHES:
        # Approximate first contact from 5237603 on a four-loop clock.
        # The guest focuses workers but does not mineral-walk out of combat.
        wave.update(tick=976, count=12, dx=APPROACHES[case], dy=-8)
        spec["front"].append(dict(wave, tick=1232, count=1))
    return spec


def review(path, limit, hashes, *, settings):
    host, game, frames, evidence = checked_front(
        path, limit, hashes, scenario(path.stem), **settings
    )
    side = host["player_id"]
    deaths = [
        (tick, owner, name)
        for tick, owner, name, *_ in game["kills"]
        if name in ("Drone", "Probe", "SCV")
    ]
    attacks = [
        (f["tick"], len(c["tags"]))
        for f in frames
        for c in f["commands"]
        if c["code"] == 1
        and c["ability"] in (23, 3674)
        and {
            u[0] for u in f.get("units", []) if not u[1] and u[2] in WORKERS
        }.intersection(c["tags"])
    ]
    return {
        "case": path.stem,
        "deaths": deaths,
        "lost": sum(o == side for _, o, _ in deaths),
        "killed": sum(o != side for _, o, _ in deaths),
        "attack": attacks[:3],
        "targets": len(evidence.get("worker_targets", [])),
        "workers": sum(not u[1] and u[2] in WORKERS for u in frames[-1]["units"]),
        "bank": frames[-1]["bank"],
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--race", choices=["Protoss", "Terran", "Zerg"], required=True)
    args, rest = parser.parse_known_args()
    settings = {
        "race": args.race,
        "seed": 6791,
        "arena": "MagannathaAIE_v2.SC2Map",
        "rush": True,
    }
    run_cases(
        __doc__,
        scenario,
        partial(review, settings=settings),
        cases=CASES,
        limits=[2688, 3360],
        argv=rest,
        **settings,
    )
