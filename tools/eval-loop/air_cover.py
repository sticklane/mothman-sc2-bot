"""Check Torches air-defense drills against the approach in replay 5238095."""

from collections import Counter
from math import dist

from front_drill import checked_front, losses, run_cases
from replay_losses import completed_hall_losses

HOME = [124.5, 159.5]
OPPONENT_FRONT = [123.5, 52.5]
HOME_TARGET = [124.5, 160.5]
SETTINGS = {
    "arena": "TorchesAIE_v4.SC2Map",
    "seed": 5238095,
    "race": "Zerg",
    "rush": True,
}
CASES = (
    "south",
    "east",
    "west",
    "patch",
    "banshee",
    "tempest",
    "ground",
    "early",
    "late",
    "single",
    "scouted",
    "scouted_early",
    "scouted_late",
    "scouted_quiet",
)
LIMITS = (6720, 7680, 8064)
BUILD_SPORE = 1167


def wave(tick, kind, x, y, count=1):
    # Debug births are observed on the next four-loop step.
    return {
        "tick": tick - 4,
        "kind": kind,
        "count": count,
        "dx": round(x - HOME[0], 2),
        "dy": round(y - HOME[1], 2),
        "ally": False,
    }


def scenario(case):
    if case not in CASES:
        raise ValueError(f"unknown approach {case}")
    front = [wave(3032, 73, 123.5, 52.5, 4), wave(3688, 73, 122, 54, 2)]
    if case.startswith("scouted"):
        # This completed structure is a visible clue only. It does not
        # produce the injected attackers or identify their destination.
        front.insert(1, wave(3192, 67, 118.5, 54.5))
        case = case.removeprefix("scouted_")
    turns = {"east": 1, "west": 3, "patch": 2}.get(case, 0)
    delay = {"early": -400, "late": 576}.get(case, 0)
    kind = {"banshee": 55, "tempest": 496, "ground": 74}.get(case, 80)
    approaches = [(4860, 123.64, 144.93), (5616, 130.24, 146.67)]
    if case == "single":
        approaches.pop()
    if case == "quiet":
        approaches.clear()
    for tick, x, y in approaches:
        for _ in range(turns):
            x, y = HOME[0] - (y - HOME[1]), HOME[1] + x - HOME[0]
        front.append(wave(tick + delay, kind, x, y))
    return {
        "home": HOME,
        "natural": HOME_TARGET,
        "advance_points": [OPPONENT_FRONT],
        "advance": True,
        "focus": False,
        "waves": [],
        "front": front,
    }


def check_advances(evidence, spec):
    """Reconcile accepted guest orders by wave, destination, and actor."""
    targets = [spec["natural"], *spec["advance_points"]]
    expected = Counter()
    wave_kinds = {}
    for entry in spec["front"]:
        if entry["kind"] == 67:
            continue
        spawn = [spec["home"][0] + entry["dx"], spec["home"][1] + entry["dy"]]
        point = min(targets, key=lambda target: dist(spawn, target))
        tick = entry["tick"] + 4
        expected[tick, tuple(point)] += entry["count"]
        wave_kinds[tick] = entry["kind"]

    rows = evidence.get("advance_targets")
    if not isinstance(rows, list) or not rows:
        raise ValueError("missing guest advance orders")
    actual = Counter()
    actors = {}
    for row in rows:
        if not isinstance(row, list) or len(row) != 3:
            raise ValueError("invalid guest advance order")
        tick, tag, point = row
        if (
            type(tick) is not int
            or tick not in wave_kinds
            or type(tag) is not int
            or tag <= 0
            or tag in actors
            or not isinstance(point, list)
            or point not in targets
        ):
            raise ValueError("invalid guest advance tick, destination or actor")
        actual[tick, tuple(point)] += 1
        actors[tag] = wave_kinds[tick]
    if actual != expected:
        raise ValueError("guest advance orders differ from planned waves")
    return actors


def combat_metrics(samples, actors):
    spores = {}
    queens = {}
    cooldowns = {}
    commands = []
    sight = warning = None
    for frame in samples:
        tick = frame["tick"]
        for command in frame["commands"]:
            if command["ability"] == BUILD_SPORE and command["code"] == 1:
                commands.append({"tick": tick, "point": command["point"]})
        for tag, enemy, kind, x, y, _, cooldown, target, *_ in frame.get("units", ()):
            if enemy and kind == 67 and warning is None:
                warning = tick
            if enemy and tag in actors:
                if kind != actors[tag]:
                    raise ValueError("observed guest actor has the wrong kind")
                if kind != 73 and sight is None:
                    sight = tick
            if enemy or kind not in (99, 126):
                continue
            shot = cooldown > cooldowns.get(tag, 0)
            cooldowns[tag] = cooldown
            observed = {"tick": tick, "point": [x, y], "target": target}
            if kind == 99 and shot:
                spores.setdefault(tag, observed)
            if kind == 126 and target in actors and actors[target] != 73:
                queen = queens.setdefault(tag, {"first_target": observed})
                if shot:
                    queen.setdefault("first_shot", observed)
    return {
        "first_pressure_seen": sight,
        "first_stargate_seen": warning,
        "spore_commands": commands,
        "first_spore_fire": min(
            spores.values(), key=lambda row: row["tick"], default=None
        ),
        "spores_firing": {tag: shot for tag, shot in spores.items()},
        "queen_engagements": queens,
    }


def final_economy(host):
    end = host["checkpoints"][-1]
    complete = end["tick"] == host["end_tick"]
    # A victory or defeat can interrupt the regular checkpoint interval.
    # Never report the last sample as a final worker count in that case.
    if not complete and (
        host["result"] not in ("Victory", "Defeat", "Tie")
        or end["tick"] >= host["end_tick"]
    ):
        raise ValueError("missing final economy checkpoint")
    return {
        "collected_minerals": host["score"]["collected_minerals"],
        "collected_vespene": host["score"]["collected_vespene"],
        "surviving_workers": end["workers"] if complete else None,
        "assigned_at_halls": (
            sum(base["assigned"] for base in end["bases"]) if complete else None
        ),
    }


def review(path, limit, hashes):
    spec = scenario(path.stem)
    host, game, samples, evidence = checked_front(
        path,
        limit,
        hashes,
        spec,
        allow_terminal=True,
        **SETTINGS,
    )
    actors = check_advances(evidence, spec)
    side = host["player_id"]
    shadow_change = (host.get("shadow") or {}).get("first_difference") or {}
    return {
        "case": path.stem,
        "result": host["result"],
        "end": host["end_tick"],
        "first": shadow_change.get("tick"),
        "charged": host["stats"]["charged_events"],
        "advance_targets": evidence["advance_targets"],
        "losses": losses(game["kills"], side),
        "completed_hall_losses": completed_hall_losses(game, side),
        "mining": final_economy(host),
        **combat_metrics(samples, actors),
    }


def main(argv=None):
    run_cases(
        __doc__, scenario, review, cases=CASES, limits=LIMITS, argv=argv, **SETTINGS
    )


if __name__ == "__main__":
    main()
