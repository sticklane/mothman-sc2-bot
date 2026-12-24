"""Attack a mineral line, then the base receiving its recalled workers."""

import itertools
import math
from collections import Counter

from evacuation_drill import HOME, MAP, SEED, SOUTH, WEST
from evacuation_drill import scenario as first_raid
from front_drill import checked_front, run_cases

SECOND = 760
# Ultralove, loop 24616. Offsets from the receiving Nexus. Omit the
# casters and air units. The guest orders one attack on each visible hall.
MELEE = [
    (109, 0.86, 4.24),
    (109, -1.10, 4.42),
    (109, -1.28, 7.67),
    (109, -2.32, 6.03),
    (109, -3.37, 4.41),
    (109, -3.42, 7.65),
]
BACK = [(107, 0.46, 11.38), (107, 0.91, 10.28), (107, -0.67, 11.0)]
CASES = ("repeat", "melee", "flank", "guarded", "small")


def scenario(key):
    if key not in CASES:
        raise ValueError("unknown repeat raid")
    spec = first_raid("mixed")
    spec.update(attack_base=True, natural=list(SOUTH), additional_bases=[list(WEST)])

    def spawn(tick, ally, kind, count, dx, dy):
        spec["front"].append(
            {
                "tick": tick,
                "ally": ally,
                "kind": kind,
                "count": count,
                "dx": WEST[0] + dx - HOME[0],
                "dy": WEST[1] + dy - HOME[1],
            }
        )

    spawn(444, True, 84, 7, -3, -3)
    if key == "guarded":
        spawn(SECOND - 40, True, 83, 10, 2, 2)
    force = MELEE if key == "melee" else MELEE + BACK
    if key == "small":
        force = [(105, 0, 5), (105, 1, 6)]
    for kind, dx, dy in force:
        if key == "flank":
            dx, dy = dy, -dx
        spawn(SECOND, False, kind, 1, dx, dy)
    return spec


def attack_targets(spec, evidence, halls):
    # Check the actual unit targets, not just the number of accepted orders.
    waves = Counter()
    for w in spec["front"]:
        if not w["ally"]:
            waves[w["tick"]] += w["count"]
    expected = Counter(
        {(False, halls[SOUTH]): waves[300], (True, halls[WEST]): waves[SECOND]}
    )
    actual = Counter((tick > SECOND, tag) for tick, _, tag in evidence["base_targets"])
    if expected != actual:
        raise ValueError("attacks did not reach the intended town halls")


def passengers(samples, receiving_hall):
    """Require an acknowledged cast and a same-tag jump within one sample."""
    casts = [
        s["tick"]
        for s in samples
        for c in s["commands"]
        if c["ability"] == 3757 and c["code"] == 1 and c["tags"] == [receiving_hall]
    ]
    if len(casts) != 1 or not 300 <= casts[0] < SECOND:
        raise ValueError("expected one Recall before the second attack")

    def probes(s, pos):
        return {
            u[0]
            for u in s["units"]
            if not u[1] and u[2] == 84 and math.dist(u[3:5], pos) < 12
        }

    for before, after in itertools.pairwise(samples):
        if (
            casts[0] <= before["tick"] < after["tick"] < SECOND
            and after["tick"] - before["tick"] == 4
        ):
            jumped = probes(before, SOUTH) & probes(after, WEST)
            if jumped:
                return casts[0], after["tick"], jumped
    raise ValueError("no observed Recall passengers")


def review(path, limit, hashes):
    spec = scenario(path.stem)
    host, game, samples, evidence = checked_front(
        path,
        limit,
        hashes,
        spec,
        arena=MAP,
        seed=SEED,
        race="Protoss",
        allow_terminal=True,
    )
    if host["end_tick"] <= SECOND:
        raise ValueError("game ended before both waves were observed")
    at = samples[SECOND // 4]
    halls = {}
    for pos in (WEST, SOUTH):
        matches = [
            u[0]
            for u in samples[75]["units"]
            if not u[1] and u[2] == 59 and math.dist(pos, u[3:5]) < 2
        ]
        if len(matches) != 1:
            raise ValueError("missing intended Nexus")
        halls[pos] = matches[0]
    attack_targets(spec, evidence, halls)
    miners = {
        u[0]
        for u in at["units"]
        if not u[1] and u[2] == 84 and math.dist(u[3:5], WEST) < 12
    }
    cast, arrival, recalled = passengers(samples, halls[WEST])
    working = {
        u[0]
        for s in samples[arrival // 4 : SECOND // 4 + 1]
        for u in s["units"]
        if u[7] == halls[WEST] and math.dist(u[3:5], WEST) < 10
    }
    if not (miners & recalled & working):
        raise ValueError("expected a working group from the first attack")
    after = samples[SECOND // 4 :]
    live = {u[0] for u in after[-1]["units"] if not u[1] and u[5] > 0}
    returned = set()
    for s in after:
        other = {
            u[0]: u[3:5]
            for u in s["units"]
            if not u[1] and u[2] == 59 and u[0] != halls[WEST]
        }
        returned.update(
            u[0]
            for u in s["units"]
            if u[0] in miners and u[7] in other and math.dist(u[3:5], other[u[7]]) < 10
        )
    commands = [
        (s["tick"], c)
        for s in after
        for c in s["commands"]
        if c["code"] == 1 and miners.intersection(c["tags"])
    ]
    own = [k[2] for k in game["kills"] if k[1] == host["player_id"]]
    return {
        "case": path.stem,
        "limit": limit,
        "result": host["result"],
        "end_tick": host["end_tick"],
        "cast": cast,
        "arrival": arrival,
        "passengers": len(recalled),
        "passengers_working": len(miners & recalled & working),
        "miners": len(miners),
        "working": len(miners & working),
        "from_south": len(miners & recalled),
        "survived": len(live & miners),
        "from_south_alive": len(live & miners & recalled),
        "mining_elsewhere": len(returned & live),
        "hall": halls[WEST] in live,
        "first_order": commands[0][0] if commands else None,
        "first_defensive_gather": next(
            (tick for tick, c in commands if c["source"] == 7 and c["ability"] == 3666),
            None,
        ),
        "other_losses": sum(
            k[1] == host["player_id"]
            and k[2] == "Probe"
            and k[0] > SECOND
            and math.dist(k[3:5], WEST) > 14
            for k in game["kills"]
        ),
        "probe_losses": own.count("Probe"),
        "nexus_losses": own.count("Nexus"),
        "minerals": host["score"]["collected_minerals"],
        "first_difference": (host.get("shadow", {}).get("first_difference") or {}).get(
            "tick"
        ),
    }


if __name__ == "__main__":
    run_cases(
        __doc__,
        scenario,
        review,
        arena=MAP,
        seed=SEED,
        race="Protoss",
        cases=CASES,
        limits=(1408, 2016),
    )
