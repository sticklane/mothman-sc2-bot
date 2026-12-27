"""Compare Roach reinforcement routes on Incorporeal using AI Arena match 5239439.

The recorded Roach and Banshee positions are shifted 5080 loops earlier. The
guest is passive and the fixtures start at full health without cloak. Structure
damage includes every attacker. Roach survival counts use the last checked
observation. In the extended trial a confirmed game result can end play early.
"""

from math import dist

from front_drill import checked_front, losses, run_cases
from loss_sources import BUILDINGS

HOME = [32.5, 139.5]
NATURAL = [59.5, 138.5]
GOAL = (113.0, 23.0)
STARPORTS = ((112.5, 19.5), (118.5, 34.5))
ROACHES = (
    (35.76, 136.75),
    (31.47, 142.51),
    (81.82, 105.35),
    (51.62, 134.18),
    (32.39, 142.69),
)
AIR = ((85.22, 85.99), (86.9, 81.7), (86.49, 90.04))
BEHIND = ((119, 19), (121, 19), (123, 19))
COHORT_TICK = 2820
AIR_TICK = 2980
EXTENDED = 4704
CASES = ("route", "ground", "behind", "early", "late", "left", "right", "single")
SETTINGS = {
    "arena": "IncorporealAIE_v4.SC2Map",
    "seed": 5239439,
    "race": "Zerg",
    "rush": True,
}


def wave(tick, kind, pos, ally=False):
    return {
        "tick": tick - 4,
        "kind": kind,
        "count": 1,
        "dx": round(pos[0] - HOME[0], 2),
        "dy": round(pos[1] - HOME[1], 2),
        "ally": ally,
    }


def scenario(case):
    if case not in CASES:
        raise ValueError(f"unknown air route case {case}")
    air = {"ground": (), "behind": BEHIND, "single": AIR[:1]}.get(case, AIR)
    tick = AIR_TICK + {"early": -64, "late": 64}.get(case, 0)
    shift = {"left": 1, "right": -1}.get(case, 0)
    front = [
        wave(COHORT_TICK, 21, (110.5, 23.5)),
        *[wave(COHORT_TICK, 28, pos) for pos in STARPORTS],
        wave(COHORT_TICK, 19, (108, 23)),
        *[wave(COHORT_TICK, 110, pos, True) for pos in ROACHES],
        *[wave(tick, 55, (x + 2.8 * shift, y + 1.1 * shift)) for x, y in air],
    ]
    return {
        "home": HOME,
        "natural": NATURAL,
        "front": front,
        "advance": False,
        "focus": False,
        "waves": [],
    }


def roaches(frame):
    return {u[0]: u for u in frame["units"] if not u[1] and u[2] == 110 and u[5] > 0}


def cohort(before, after):
    newly_seen = roaches(after)
    for tag in roaches(before):
        newly_seen.pop(tag, None)
    matches = [
        [tag for tag, unit in newly_seen.items() if dist(unit[3:5], pos) <= 0.75]
        for pos in ROACHES
    ]
    if any(len(tags) != 1 for tags in matches):
        raise ValueError("could not verify each injected Roach from its spawn position")
    tags = {tags[0] for tags in matches}
    if len(tags) != len(ROACHES):
        raise ValueError("injected Roach positions matched the same unit")
    return tags


def outbound(frame, own, injected):
    enemy = {u[0]: u[3:5] for u in frame["units"] if u[1] and u[5] > 0}
    for command in frame["commands"]:
        if command["source"] != 2 or command["ability"] != 23 or command["code"] != 1:
            continue
        target = command.get("point") or enemy.get(command["target"])
        if (
            target
            and dist(target, GOAL) < dist(NATURAL, GOAL) - 6
            and any(
                tag in injected
                and tag in own
                and dist(target, GOAL) < dist(own[tag][3:5], GOAL)
                for tag in command["tags"]
            )
        ):
            return True
    return False


def measure(samples, kills, side):
    start = COHORT_TICK // 4
    if len(samples) <= start:
        raise ValueError("game ended before the reinforcement wave")
    injected = cohort(samples[start - 1], samples[start])
    reached = set()
    first_outbound = first_air = first_hurt = None
    starports = {pos: None for pos in STARPORTS}
    for frame in samples[start:]:
        tick = frame["tick"]
        own = roaches(frame)
        for tag, unit in own.items():
            if dist(unit[3:5], GOAL) <= 5:
                reached.add(tag)
            if first_hurt is None and tag in injected and unit[5] < 145:
                first_hurt = tick
        if first_outbound is None and outbound(frame, own, injected):
            first_outbound = tick
        for unit in frame["units"]:
            if not unit[1] or unit[5] <= 0:
                continue
            if unit[2] == 55 and first_air is None:
                first_air = tick
            pos = tuple(unit[3:5])
            if unit[2] == 28 and pos in starports:
                prior = starports[pos]
                starports[pos] = unit[5] if prior is None else min(prior, unit[5])
    for tick, owner, kind, x, y, *_ in kills:
        if tick >= COHORT_TICK and owner != side and kind == "Starport":
            for pos in STARPORTS:
                if dist(pos, (x, y)) <= 1:
                    starports[pos] = 0
    alive = roaches(samples[-1]).keys()
    return {
        "first_outbound_attack": first_outbound,
        "first_banshee_seen": first_air,
        "first_injected_damage": first_hurt,
        "injected": {
            "spawned": len(injected),
            "reached": len(reached & injected),
            "alive": len(alive & injected),
        },
        "other": {"reached": len(reached - injected), "alive": len(alive - injected)},
        "starports": [
            {
                "position": pos,
                "minimum_hp": hp,
                "maximum_hp_loss": None if hp is None else 1300 - hp,
            }
            for pos, hp in starports.items()
        ],
    }


def review(path, limit, hashes):
    host, game, samples, _ = checked_front(
        path,
        limit,
        hashes,
        scenario(path.stem),
        allow_terminal=limit == EXTENDED,
        **SETTINGS,
    )
    shadow = (host.get("shadow") or {}).get("first_difference") or {}
    side = host["player_id"]
    return dict(
        case=path.stem,
        result=host["result"],
        end_tick=host["end_tick"],
        shadow_first_difference=shadow.get("tick"),
        **measure(samples, game["kills"], side),
        losses=losses(game["kills"], side),
        structure_losses=[
            [tick, kind, attacker]
            for tick, owner, kind, _, _, attacker, structure in game["kills"]
            if tick >= COHORT_TICK
            and owner != side
            and (structure or kind in BUILDINGS)
        ],
        charged=host["stats"]["charged_events"],
    )


if __name__ == "__main__":
    run_cases(
        "5239439 Roach reinforcement routes",
        scenario,
        review,
        cases=CASES,
        limits=(4048, 4300, EXTENDED),
        **SETTINGS,
    )
