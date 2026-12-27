"""Compare Marine pursuit on Torches using an approximation of match 5238099.

The fixture preserves the Terran spawn and stages a fixed enemy front before
injecting air or ground units. Spawn loops, positions, and guest kite goals
are presets. They do not reproduce the replay's timing, production, or enemy
orders. Checked studies can end early with matching terminal results. The
four-loop host samples store combined health and shield. Changes can include
damage from any source and regeneration. Orders and center distances describe
the sampled decision, with no estimate of hits or firing range.
"""

from collections import Counter, defaultdict
from math import dist

from front_drill import checked_front, losses, run_cases

HOME = [124.5, 159.5]
MARINE, TEMPEST, ZEALOT, STALKER = 48, 496, 73, 74
ATTACK_ABILITIES = {23, 3674}
SETTINGS = {
    "arena": "TorchesAIE_v4.SC2Map",
    "race": "Terran",
    "rush": True,
    "seed": 5238099,
}
CASES = (
    "cross",
    "early",
    "late",
    "double",
    "cross-right",
    "release",
    "still",
    "stalkers",
    "static",
    "ground",
)
CITY = (
    (60, 115.0, 51.0),
    (62, 113.5, 54.5),
    (67, 118.5, 54.5),
    (72, 110.5, 52.5),
    (1910, 116.0, 57.0),
)


def spawn(tick, kind, count, x, y):
    return {
        "tick": tick,
        "kind": kind,
        "count": count,
        "dx": round(x - HOME[0], 2),
        "dy": round(y - HOME[1], 2),
        "ally": False,
    }


def scenario(case):
    if case not in CASES:
        raise ValueError(f"unknown air pursuit case {case}")
    front = [spawn(3240, kind, 1, x, y) for kind, x, y in CITY]
    goal = [108, 74]
    tick = {"early": 4468, "late": 4724, "release": 5264}.get(case, 4596)
    if case == "ground":
        front.append(spawn(4300, ZEALOT, 3, 110, 56))
        goal = [128, 74]
    else:
        front.append(spawn(3700, ZEALOT, 3, 115, 55))
        if case in ("stalkers", "static"):
            front.append(spawn(tick, STALKER, 3, 117, 56))
        else:
            front.append(spawn(tick, TEMPEST, 1, 118.5, 51.9))
        if case in ("double", "release"):
            front.append(spawn(tick + 352, TEMPEST, 1, 116, 65))
        if case == "cross-right":
            goal = [145, 68]
    return {
        "home": HOME,
        "natural": goal,
        "waves": [],
        "front": front,
        "focus": False,
        "kite": case not in ("ground", "still", "static"),
    }


def measure(samples):
    air = {}
    orders = defaultdict(list)
    first = None
    for frame in samples:
        tick = frame["tick"]
        units = frame.get("units", [])
        marines = {u[0]: u for u in units if not u[1] and u[2] == MARINE and u[5] > 0}
        tempests = {u[0]: u for u in units if u[1] and u[2] == TEMPEST and u[5] > 0}
        for tag, unit in tempests.items():
            life = unit[5]
            sample = air.setdefault(tag, {"tag": tag, "samples": 0, "changes": []})
            if not sample["changes"] or life != sample["changes"][-1][1]:
                sample["changes"].append([tick, life])
            sample["samples"] += 1
            sample["last_observed_tick"] = tick

        for command in frame["commands"]:
            tag = command["target"]
            if (
                command["code"] != 1
                or command["ability"] not in ATTACK_ABILITIES
                or tag not in tempests
            ):
                continue
            recipients = sorted(marines.keys() & set(command["tags"]))
            if not recipients:
                continue
            distances = [
                [marine, round(dist(marines[marine][3:5], tempests[tag][3:5]), 2)]
                for marine in recipients
            ]
            order = {"tick": tick, "target": tag, "recipient_distances": distances}
            orders[tag].append(order)
            if first is None:
                first = order

    recipients = set()
    for tag, sample in air.items():
        values = [life for _, life in sample["changes"]]
        targeted = {
            marine
            for order in orders[tag]
            for marine, _ in order["recipient_distances"]
        }
        recipients.update(targeted)
        sample.update(
            first_health_plus_shield=values[0],
            min_health_plus_shield=min(values),
            last_health_plus_shield=values[-1],
            distinct_recipients=len(targeted),
            targeting_orders=orders[tag],
        )
    return {
        "first_tempest_target": first,
        "distinct_marine_recipients": len(recipients),
        "tempests": list(air.values()),
    }


def review(path, limit, hashes):
    host, game, samples, guest = checked_front(
        path, limit, hashes, scenario(path.stem), allow_terminal=True, **SETTINGS
    )
    kite = guest.get("kite_orders", [])
    shadow = (host.get("shadow") or {}).get("first_difference") or {}
    return {
        "case": path.stem,
        "result": host["result"],
        "end_tick": host["end_tick"],
        "losses": losses(game["kills"], host["player_id"]),
        **measure(samples),
        "kite_orders": len(kite),
        "kite_abilities": Counter(ability for _, _, ability in kite),
        "charged": host["stats"]["charged_events"],
        "shadow_first_difference": shadow.get("tick"),
    }


def main():
    run_cases(
        __doc__,
        scenario,
        review,
        cases=CASES,
        limits=(6048, 6720, 7392, 8064),
        **SETTINGS,
    )


if __name__ == "__main__":
    main()
