"""Worker harassment and mass attacks before the first defender in 5232911, 5232912 and 5237603."""

import argparse
from functools import partial

from front_drill import checked_front, run_cases
from worker_rush_economy import measure

HOME = [38.5, 141.5]
APPROACHES = {"line": -8, "main": -4, "side": 6}
CASES = ["drone", "near", "probe", "pair", "pass", "scv", *APPROACHES]
ATTACKERS = {"Drone": 104, "Probe": 84, "SCV": 45}
WORKERS = set(ATTACKERS.values())


def scenario(case, *, attacker="Drone", offset=0, attackers=13):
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
        wave.update(
            tick=976 + offset,
            count=attackers - 1,
            dx=APPROACHES[case],
            dy=-8,
            kind=ATTACKERS[attacker],
        )
        spec["front"].append(dict(wave, tick=1232 + offset, count=1))
    return spec


def review(path, limit, hashes, *, settings, build=scenario):
    raid = build(path.stem)
    host, game, frames, evidence = checked_front(path, limit, hashes, raid, **settings)
    last = host["checkpoints"][-1]
    if last["tick"] != limit:
        raise ValueError("missing final mining sample")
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
        "mining": sum(b["assigned"] for b in last["bases"]),
        "minerals": host["score"]["collected_minerals"],
        "rush_economy": measure(host, game, frames, raid),
        "charged": host["stats"]["charged_events"],
        "change": ((host.get("shadow") or {}).get("first_difference") or {}).get(
            "tick"
        ),
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--race", choices=["Protoss", "Terran", "Zerg"], required=True)
    parser.add_argument("--standard", action="store_true", help="Use the macro opening")
    parser.add_argument(
        "--attacker", choices=ATTACKERS, default="Drone", help="Mass pulls only"
    )
    parser.add_argument(
        "--offset", type=int, default=0, help="Shift both mass waves by game loops"
    )
    parser.add_argument(
        "--attackers",
        type=int,
        choices=range(5, 17),
        default=13,
        help="Total workers in mass attacks including the final arrival",
    )
    args, rest = parser.parse_known_args()
    if args.offset % 4 or not -448 <= args.offset <= 448:
        parser.error("use a four-loop offset within 20 seconds of the recorded entry")
    build = partial(
        scenario, attacker=args.attacker, offset=args.offset, attackers=args.attackers
    )
    settings = {
        "race": args.race,
        "seed": 6791,
        "arena": "MagannathaAIE_v2.SC2Map",
        "rush": not args.standard,
    }
    run_cases(
        __doc__,
        build,
        partial(review, settings=settings, build=build),
        cases=CASES,
        limits=[2688, 3360],
        argv=rest,
        **settings,
    )
