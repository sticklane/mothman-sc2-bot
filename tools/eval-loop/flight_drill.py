"""Check local anti-air against a real transport while a second base mines or fights."""

import argparse
from collections import Counter
from functools import partial
from math import dist

from clips import _streams
from evacuation_drill import HOME, MAP, NORTH, SEED, SOUTH, line
from front_drill import checked_front, run_cases
from line_pressure import GROUND_RESERVE_TICK, hall_recovery, response_at_hall
from line_pressure import scenario as ground_scenario
from native_duel import PAYLOADS

NAMES = {
    893: b"OverlordTransport",
    9: b"Baneling",
    54: b"Medivac",
    48: b"Marine",
    81: b"WarpPrism",
    73: b"Zealot",
}

# The target is the hall-relative unload in replay 5239785. An unupgraded
# transport is slower than the replay attacker. Score from observed contact.
LANDING = [57.37, 54]
START = (42, 52)
APPROACHES = {"west": START, "south": (55, 40), "east": (79, 54)}
TRANSFER_CASES = (
    "rear",
    "east",
    "ridge",
    "rear-two",
    "east-light",
    "near-prism",
    "east-medivac",
)
POSTS = {
    "rear": (61, 65),
    "east": (67, 59),
    "near": (60, 52),
    "ridge": (51.8, 67.3),
    "south": (60, 34),
}
ROACH_TICK = 400
CASES = (
    "rear",
    "east",
    "near",
    "ridge",
    "south",
    "rear-two",
    "east-two",
    "near-two",
    "rear-flyby",
    "rear-flyby-two",
    "rear-empty",
    "east-empty",
    "rear-light",
    "east-light",
    "rear-medivac",
    "east-medivac",
    "near-medivac",
    "rear-prism",
    "east-prism",
    "near-prism",
)


def scenario(key, *, start=START):
    post, *options = key.split("-")
    spec = ground_scenario("bane-north")
    front = spec["front"] = [w for w in spec["front"] if w["ally"]]
    (guards,) = [w for w in front if w["ally"] and w["kind"] == 48]
    x, y = POSTS[post]
    guards.update(dx=x - HOME[0], dy=y - HOME[1], count=6 if "light" in options else 13)

    def wave(tick, kind, count, x, y):
        front.append(
            {
                "tick": tick,
                "kind": kind,
                "count": count,
                "ally": False,
                "dx": x - HOME[0],
                "dy": y - HOME[1],
            }
        )

    ship = 54 if "medivac" in options else 81 if "prism" in options else 893
    wave(180, ship, 1, *start)
    if "empty" not in options:
        wave(180, *PAYLOADS[ship], *start)
    if "two" in options:
        wave(ROACH_TICK, 110, 3, 75, 29)
    spec["flight"] = "flyby" if {"empty", "flyby"}.intersection(options) else "drop"
    spec["natural"] = [72, 45] if "flyby" in options else LANDING[:]
    return spec


def transport_records(path, side):
    births, deaths = {}, {}
    with _streams(path) as (archive, _, protocol):
        data = archive.read_file("replay.tracker.events")
        for e in protocol.decode_replay_tracker_events(data):
            name = e["_event"].rsplit(".", 1)[-1]
            if name not in ("SUnitBornEvent", "SUnitDiedEvent"):
                continue
            tag = e["m_unitTagIndex"] << 18 | e["m_unitTagRecycle"]
            point = (e["m_x"], e["m_y"])
            if name == "SUnitBornEvent" and e["m_controlPlayerId"] == side:
                births[tag] = (e["m_unitTypeName"], e["_gameloop"], point)
            if name == "SUnitDiedEvent":
                deaths[tag] = (e["_gameloop"], point, e.get("m_killerUnitTagIndex"))
    return births, deaths


def check_flight(samples, spec, log, births, deaths, *, start=START):
    # Replay tracker identities use the low 32 bits of API tags.
    ship, cargo = log["ship"], log["cargo"]
    (kind,) = [
        w["kind"] for w in spec["front"] if not w["ally"] and w["kind"] in PAYLOADS
    ]
    keys = {tag: tag & 0xFFFFFFFF for tag in [ship, *cargo]}
    if len(set(keys.values())) != len(keys):
        raise ValueError("ambiguous flight tags")
    for tag, key in keys.items():
        name = NAMES[kind if tag == ship else PAYLOADS[kind][0]]
        if (
            key not in births
            or births[key][0] != name
            or not log["board"] - 4 <= births[key][1] <= log["board"]
            or dist(births[key][2], start) > 3
        ):
            raise ValueError("transport or passenger spawn disagrees with replay")
    sightings = [
        (s["tick"], u)
        for s in samples[1:]
        for u in s["units"]
        if u[1] and u[0] == ship and u[2] == kind and u[5] > 0
    ]
    if (
        not sightings
        or sightings[0][0] <= log["depart"]
        or min(dist(u[3:5], NORTH) for _, u in sightings) > 14.5
    ):
        raise ValueError("transport failed to approach the working base after boarding")
    death = deaths.get(keys[ship])
    if death and death[0] < sightings[0][0]:
        raise ValueError("transport died before sighting")
    landed = {tag for _, tag, _ in log["landed"]}
    for tick, tag, point in log["landed"]:
        if (
            tick > samples[-1]["tick"]
            or dist(point, spec["natural"]) > 4
            or (death and tick > death[0] + 4)
            or (keys[tag] in deaths and deaths[keys[tag]][0] < tick)
        ):
            raise ValueError("passenger did not land at the target")
    # SC2 can report the nearest ground tile when the ship dies over a
    # cliff. Require the same death loop, adjacent tiles and no other killer.
    for tag in set(cargo) - landed:
        if death:
            lost = deaths.get(keys[tag])
            if (
                not lost
                or lost[0] != death[0]
                or lost[2] is not None
                or any(abs(a - b) > 1 for a, b in zip(lost[1], death[1]))
            ):
                raise ValueError("unconfirmed transport casualty")
        elif spec["flight"] == "drop" or keys[tag] in deaths:
            raise ValueError("unresolved passenger")
    return {
        "first_seen": sightings[0][0],
        "first_hp_drop": next(
            (t for t, u in sightings if u[5] < sightings[0][1][5]), None
        ),
        "ship_death": death[0] if death else None,
        "first_landing": min((t for t, _, _ in log["landed"]), default=None),
        "landed": len(landed),
        "lost_aboard": len(cargo) - len(landed) if death else 0,
    }


def review(path, limit, hashes, *, start=START):
    spec = scenario(path.stem, start=start)
    host, game, samples, evidence = checked_front(
        path, limit, hashes, spec, arena=MAP, seed=SEED, race="Terran"
    )
    report = evidence["flight"]
    side = host["player_id"]
    flight = check_flight(
        samples,
        spec,
        report,
        *transport_records(path.with_suffix(".SC2Replay"), 3 - side),
        start=start,
    )
    (guards,) = [w for w in spec["front"] if w["ally"] and w["kind"] == 48]
    first = GROUND_RESERVE_TICK // 4 + 1
    initial = {u[0]: u for u in samples[first]["units"] if not u[1] and u[2] == 48}
    post = POSTS[path.stem.split("-")[0]]
    if len(initial) != guards["count"] or any(
        dist(post, u[3:5]) > 4 for u in initial.values()
    ):
        raise ValueError("incorrect initial guard post")
    targets = evidence.get("advance_targets", [])
    second = {
        tag for t, tag, point in targets if t == ROACH_TICK + 4 and point == [64, 33]
    }
    expected = 3 if path.stem.endswith("-two") else 0
    nearby = {
        u[0]
        for s in samples
        if ROACH_TICK < s["tick"] <= ROACH_TICK + 12
        for u in s["units"]
        if u[1] and u[2] == 110 and dist(u[3:5], SOUTH) < 12
    }
    if len(targets) != expected or len(second) != expected or nearby != second:
        raise ValueError("missing or misdirected second raid")
    losses = [k for k in game["kills"] if k[1] == side]
    result = {
        "case": path.stem,
        **flight,
        "losses": Counter(k[2] for k in losses),
        "minerals": host["score"]["collected_minerals"],
        "charged": host["stats"]["charged_events"],
        "first_change": (host.get("shadow", {}).get("first_difference") or {}).get(
            "tick"
        ),
    }
    for site, center, attackers in (
        ("north", NORTH, {report["ship"], *report["cargo"]}),
        ("south", SOUTH, second),
    ):
        result[site] = {
            "workers_lost": sum(
                k[2] == "SCV" and dist(k[3:5], center) < 12 for k in losses
            ),
            "line": line(samples, center, worker=45, hall=18),
            "hall": hall_recovery(samples, center, host, game),
            "response": response_at_hall(
                samples[first:], center, set(initial), attackers
            ),
        }
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("--approach", choices=APPROACHES, default="west")
    opts, remaining = parser.parse_known_args(argv)
    origin = APPROACHES[opts.approach]
    run_cases(
        __doc__ + " Use --approach west, south or east.",
        partial(scenario, start=origin),
        partial(review, start=origin),
        arena=MAP,
        seed=SEED,
        race="Terran",
        cases=CASES if origin == START else TRANSFER_CASES,
        limits=(896,),
        argv=remaining,
    )


if __name__ == "__main__":
    main()
