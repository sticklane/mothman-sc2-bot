"""Worker harassment and mass attacks before the first defender in 5232911, 5232912 and 5237603."""

import argparse
from functools import partial
from math import dist

from builder_contact import builder_outcome
from front_drill import checked_front, run_cases
from probe_defense import START
from worker_contact import contact
from worker_rush_economy import measure

HOME = [38.5, 141.5]
APPROACHES = {"line": -8, "main": -4, "side": 6}
CASES = ["drone", "near", "probe", "pair", "pass", "scv", *APPROACHES]
TORCHES = ["drone", "near", "probe", "pair", "pass", "scv", "contact", "hit-walk"]
FOUNDATION = ["foundation", "foundation-walk", "foundation-pass"]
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


def torches(case):
    """Mirror early scouts and isolate one Drone from match 5238463."""
    if case not in TORCHES + FOUNDATION:
        raise ValueError("unknown Torches case")
    spec = scenario(case)
    spec["home"] = START["home"]
    spec["natural"] = [130.5, 159.5]
    wave = spec["front"][0]
    wave.update(dx=5, dy=-3 if case == "near" else 2)
    if case == "pass":
        spec["withdraw"] = [113.0, 151.0]
    if case in ("contact", "hit-walk"):
        wave.update(tick=2000, dx=-0.61, dy=-3.09)
        spec["natural"] = [123.172607421875, 156.1806640625]
    if case in FOUNDATION:
        # Replay the end of the chase from the observed approach to the
        # second base. The original 2000 arrival sometimes chose a miner.
        wave.update(tick=2176, dx=-25.15, dy=-4.6)
        spec["natural"] = [97.5, 156.0]
        if case == "foundation-pass":
            spec.update(focus=False, withdraw=[113.0, 151.0])
    if case in ("hit-walk", "foundation-walk"):
        # The replay's mineral click at 2013 preceded a Gateway click at 2027.
        # Here both arms keep targeting workers to isolate the movement.
        spec["worker_walk"] = [
            {
                "spawn": wave["tick"],
                "mineral": [131.0, 159.5],
                "approach": spec["natural"],
                "cycles": [],
                "after_hit": 12,
            }
        ]
    return spec


def reactive_walk(frames, evidence, report, plan):
    """Require the observed hit, actual mineral movement and a resumed worker attack."""
    orders = evidence.get("worker_walk_orders", [])
    samples = evidence.get("worker_walk_observed", [])
    if len(orders) != 2 or len(samples) != 2:
        raise ValueError("incomplete mineral walk")
    gather, attack = orders
    actor = report["actor_tag"]
    hit = report["first_hit"]
    if (
        not hit
        or abs(hit["tick"] - gather[0]) > 4
        or gather[1:4] != [plan["spawn"], actor, 3666]
        or attack[:4] != [gather[0] + plan["after_hit"], plan["spawn"], actor, 23]
    ):
        raise ValueError("walk did not follow worker contact")
    for order, sample, abilities in zip(
        orders, samples, ((1, 1183, 3666), (23, 3674)), strict=True
    ):
        if (
            sample[:2] != [order[0] + 4, actor]
            or sample[2] not in abilities
            or sample[3] != order[4]
        ):
            raise ValueError("walk command was not observed on its target")
    positions = {
        f["tick"]: {u[0]: u for u in f.get("units", [])}
        for f in frames
        if f["tick"] in (gather[0], attack[0])
    }
    start = positions.get(gather[0], {}).get(actor)
    end = positions.get(attack[0], {}).get(actor)
    victim = positions.get(attack[0], {}).get(attack[4])
    if not start or not end or not victim or victim[1] or victim[2] not in WORKERS:
        raise ValueError("missing Drone or worker target")
    progress = dist(start[3:5], plan["mineral"]) - dist(end[3:5], plan["mineral"])
    if progress <= 0:
        raise ValueError("no progress toward mineral")
    return {
        "gather": gather[0],
        "attack": attack[0],
        "progress": progress,
        "worker_tag": victim[0],
    }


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
    details = {}
    if (
        len(raid["front"]) == 1
        and raid["front"][0]["count"] == 1
        and raid["front"][0]["kind"] == ATTACKERS["Drone"]
    ):
        report = contact(frames, evidence, start=raid["front"][0]["tick"], end=limit)
        details["contact"] = report
        details["builder"] = builder_outcome(host, game, frames, report)
        if path.stem in ("foundation", "foundation-walk") and not details["builder"]:
            raise ValueError("no confirmed builder contact at the expansion")
        if path.stem == "contact" and not report["first_hit"]:
            raise ValueError("no worker contact in control")
        if raid.get("worker_walk"):
            details["walk"] = reactive_walk(
                frames, evidence, report, raid["worker_walk"][0]
            )
    return {
        **details,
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
    parser.add_argument(
        "--torches", action="store_true", help="Use the Torches scout and contact cases"
    )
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
    if args.torches:
        if args.offset or args.attackers != 13 or args.attacker != "Drone":
            parser.error("mass attacks require the default map")
        settings.update(seed=START["replay"], arena=START["map"])
        build = torches
    cases = TORCHES if args.torches else CASES
    if args.torches and args.standard and args.race != "Zerg":
        cases = cases + FOUNDATION
    run_cases(
        __doc__,
        build,
        partial(review, settings=settings, build=build),
        cases=cases,
        limits=[2688, 3360, 4704],
        argv=rest,
        **settings,
    )
