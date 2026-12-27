"""Compare escort and assault decisions on fixed SC2 encounters."""

import argparse
import json
import math
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, replace
from pathlib import Path

import builder_drill
from assault_study import frames, replay, score
from cohesion_review import ARMY_SOURCE, COOLDOWN_RISE, first_change
from native_match import run_match
from native_opening import sha256
from reinforcement_drill import march_restarts

CASES = ("column", "near", "back", "thin", "mass", "light", "solo", "none", "far")
LEVEL = "UltraloveAIE_v2.SC2Map"
START = 400
END = 1120
SIEGE_SOURCE = 8


def scenario(key):
    """Approximate player vision in the second TvP growth drill at loop 9104."""
    if key not in CASES:
        raise ValueError("unknown screen case")
    waves = []

    def add(ally, kind, x, y, count=1, tick=START):
        waves.append(
            {
                "tick": tick,
                "kind": kind,
                "count": count,
                "dx": x - 141.5,
                "dy": y - 137.5,
                "ally": ally,
            }
        )

    # Shift only first contact. The back case puts the front outside tank range.
    shift = {"near": 1, "back": -1}.get(key, 0)
    if key != "none":
        add(True, 32, 113 if key == "far" else 103, 127)
        if key not in ("far", "solo"):
            add(True, 33, 105, 127)
            add(True, 33, 102, 125)
    add(True, 48, 101, 123, 3)
    add(True, 48, 111, 135, 3 if key == "thin" else 12)
    add(False, 311, 92 + shift, 121, 5)
    add(False, 74, 91 + shift, 119, 6 if key == "mass" else 1)
    if key not in ("light", "solo"):
        add(False, 311, 91, 124, 2, 448)
        add(False, 73, 92, 123, 1, 448)
    return waves


def approach(key):
    """Adapt the sighting and second approach in Zerg rush replay 5229227."""
    waves = []

    def add(tick, kind, x, y, count=1):
        waves.append(
            {
                "tick": tick,
                "kind": kind,
                "count": count,
                "ally": kind in (105, 110),
                "dx": x - 42.5,
                "dy": y - 40.5,
            }
        )

    add(240, 32, 147.69, 123.04)
    if key != "one":
        add(240, 32, {"near": 158, "far": 165}.get(key, 161.08), 120.61)
    add(240, 105, 154, 120, 8)
    if key == "screen":
        add(240, 48, 151, 120, 3)
    # Group nearby spawns from the second approach at loop 7124.
    add(400, 105, 143, 106, 4)
    add(400, 105, 147, 106, 5)
    add(400, 110, 144, 106)
    add(400, 110, 139, 103, 2)
    if key != "thin":
        add(400, 110, 136, 102)
    if key == "mass":
        add(400, 110, 142, 104, 3)
    return waves


@dataclass(frozen=True)
class Drill:
    level: str
    seed: int
    race: str
    opponent: str
    home: tuple[int, int]
    start: int
    end: int
    cases: tuple[str, ...]
    waves: Callable[[str], list[dict]]
    support: bool
    wait_for_support: bool = True


def _wave(drill, tick, ally, kind, count, x, y):
    return {
        "tick": tick,
        "ally": ally,
        "kind": kind,
        "count": count,
        "dx": x - drill.home[0] - 0.5,
        "dy": y - drill.home[1] - 0.5,
    }


def rally(key):
    """Vary the spacing and mobile defense in blocked third-base seed 7233542."""
    if key not in RALLY.cases:
        raise ValueError("unknown rally case")
    waves = [_wave(RALLY, 240, True, 110, 1, 92.625, 79)]
    if key != "solo":
        x, y = {"near": (92, 81), "middle": (89, 92)}.get(key, (86.5, 98.5))
        waves.append(_wave(RALLY, 240, True, 110, 1, x, y))
        waves.append(_wave(RALLY, 240, True, 110, 1, x - 0.75, y + 1))
    waves.append(
        _wave(
            RALLY,
            240,
            False,
            105,
            {"thin": 1, "crowd": 5, "four": 4}.get(key, 3),
            93.25,
            70.75,
        )
    )
    if key != "lings":
        waves.append(_wave(RALLY, 276, False, 110, 4, 94, 68))
        waves.append(_wave(RALLY, 300, False, 110, 4, 94, 68))
    return waves


RALLY = Drill(
    "IncorporealAIE_v4.SC2Map",
    7233542,
    "Zerg",
    "Zerg",
    (32, 139),
    240,
    1568,
    ("late", "near", "middle", "solo", "thin", "lings", "four", "crowd"),
    rally,
    False,
)


def column_guard(key):
    """Compare Tank escort against a fixed front and optional threats at home."""
    if key not in COLUMN_GUARD.cases:
        raise ValueError("unknown column guard case")
    waves = []

    def add(tick, ally, kind, count, x, y):
        waves.append(_wave(COLUMN_GUARD, tick, ally, kind, count, x, y))

    add(200, True, 18, 1, 32.5, 113.5)
    add(200, True, 18, 1, 32.5, 85.5)
    # Meet the first wave at the enemy base. In the moving control the
    # scout instead follows a retreating enemy, changing the route.
    moving = key == "moving"
    add(240, True, 48, 1, *((105, 79) if moving else (136, 52)))
    add(
        240,
        False,
        48,
        2 if key == "quiet" else 3,
        *((109, 77) if moving else (138, 52)),
    )
    if key != "quiet":
        add(240, False, 51, 2, *((110, 79) if moving else (138, 54)))
    add(240, True, 48, 8 if key == "short" else 12, 37, 110)
    add(440, True, 33, 1, 40, 130)
    add(440, True, 33, 1, 41, 130)
    if key == "raid":
        add(424, False, 49, 2, 33, 106)
    add(448, True, 48, 1, 40, 128)
    add(1000, False, 48, 5, 115, 77)
    add(1000, False, 51, 4, 116, 76)
    if key == "late":
        add(500, False, 49, 2, 33, 106)
    if key == "near":
        add(1040, False, 48, 3, 108, 75)
    if key in ("air", "air-early", "air-late"):
        add({"air-early": 980, "air-late": 1020}.get(key, 1000), False, 55, 1, 115, 75)
    return waves


COLUMN_GUARD = Drill(
    "AcropolisAIE.SC2Map",
    6795,
    "Terran",
    "Terran",
    (33, 138),
    200,
    2600,
    (
        "line",
        "air",
        "air-early",
        "air-late",
        "raid",
        "late",
        "quiet",
        "short",
        "near",
        "moving",
    ),
    column_guard,
    support=True,
    wait_for_support=True,
)


def advance(key):
    """Recreate the TvP approach after packing on Acropolis, seed 5271857."""
    if key not in ADVANCE.cases:
        raise ValueError("unknown advance case")
    # Use the two observed forward Tank positions and the defenders seen
    # at loop 7960. Start mobile so the controller chooses where to deploy.
    following = key.startswith("follow-")
    key = key.removeprefix("follow-")
    tank = (57.57, 97) if key == "exposed" else (61.38, 96.03)
    screen = {"ahead": (54.5, 96), "behind": (68, 93)}.get(key, (61.4, 95))
    start = ADVANCE.start
    waves = [
        _wave(ADVANCE, start, True, 48, 3, *screen),
        _wave(ADVANCE, start, True, 48, 5, 66, 95.5),
        _wave(ADVANCE, start, False, 73, 1, 50.9, 98),
        _wave(ADVANCE, start, False, 311, 1, 49.9, 99.1),
    ]
    if key != "scouts":
        waves.extend(
            [
                _wave(ADVANCE, start, False, 311, 1, 49.6, 100.1),
                _wave(ADVANCE, start, False, 77, 1, 48.8, 98.5),
                _wave(
                    ADVANCE, start, False, 74, 5 if key == "heavy" else 3, 46.8, 99.7
                ),
            ]
        )
    # Give the infantry three observations before the first Tank arrives.
    if following:
        waves.append(_wave(ADVANCE, start + 12, True, 33, 1, *tank))
    else:
        waves.insert(0, _wave(ADVANCE, start, True, 33, 1, *tank))
    if key != "alone":
        delay = {"early": 0, "late": 132}.get(key, 64)
        waves.append(_wave(ADVANCE, start + delay, True, 33, 1, 68.4, 94))
    return waves


ADVANCE = Drill(
    "AcropolisAIE.SC2Map",
    5271857,
    "Terran",
    "Protoss",
    (142, 33),
    400,
    1120,
    (
        "level",
        "ahead",
        "behind",
        "exposed",
        "early",
        "late",
        "alone",
        "scouts",
        "heavy",
        "follow-level",
        "follow-ahead",
        "follow-heavy",
        "follow-alone",
        "follow-late",
    ),
    advance,
    support=True,
)


def ambush(key):
    """Vary support arrival and the second line of defenders in ZvZ seed 5229046."""
    if key not in AMBUSH.cases:
        raise ValueError("unknown ambush case")
    waves = []
    waves.append(_wave(AMBUSH, 240, True, 110, 4, 113, 131))
    waves.append(_wave(AMBUSH, 272, False, 110, 1, 122, 137))
    if key != "lone":
        waves.append(_wave(AMBUSH, 288, False, 110, 2, 124, 136))
        waves.append(_wave(AMBUSH, 292, False, 107, 2, 126, 136))
        waves.append(
            _wave(AMBUSH, 300, False, 105, 10 if key == "pursuit" else 2, 125, 135)
        )
    if key != "alone":
        x, y = {"near": (108, 129), "middle": (90, 110)}.get(key, (65, 70))
        waves.append(_wave(AMBUSH, 272, True, 105, 27, x, y))
    return waves


def ramp(key):
    """Recreate the scattered approach to the north base in AI Arena 5230727."""
    if key not in RAMP.cases:
        raise ValueError("unknown ramp case")
    waves = []
    waves.append(_wave(RAMP, 240, True, 110, 1, 116, 154))
    waves.append(_wave(RAMP, 240, True, 105, 6, 121, 148))
    for x, y, count in ((100, 149, 1), (84, 129, 1), (84, 109, 1), (84, 88, 3)):
        waves.append(_wave(RAMP, 240, True, 110, count, x, y))
    waves.append(_wave(RAMP, 240, False, 110, 3 if key == "thin" else 12, 122, 155))
    if key != "thin":
        waves.append(_wave(RAMP, 760, False, 110, 3, 123, 155))
    return waves


RAMP = Drill(
    "TorchesAIE_v4.SC2Map",
    5230727,
    "Zerg",
    "Zerg",
    (124, 48),
    240,
    1488,
    ("ramp", "thin"),
    ramp,
    support=False,
)


AMBUSH = Drill(
    "UltraloveAIE_v2.SC2Map",
    5229046,
    "Zerg",
    "Zerg",
    (42, 46),
    240,
    1264,
    ("late", "near", "middle", "pursuit", "alone", "lone"),
    ambush,
    support=False,
)

COVER = Drill(
    LEVEL, 5227978, "Terran", "Protoss", (141, 137), START, END, CASES, scenario, True
)
ASSAULT = Drill(
    "LeyLinesAIE_v3.SC2Map",
    6791,
    "Zerg",
    "Terran",
    (42, 40),
    240,
    960,
    ("pair", "thin", "mass", "screen", "near", "far", "one"),
    approach,
    support=False,
    wait_for_support=False,
)
BUILDER = Drill(
    "AcropolisAIE.SC2Map",
    6791,
    "Terran",
    "Zerg",
    (142, 33),
    4,
    7200,
    tuple(builder_drill.CASES),
    builder_drill.scenario,
    True,
)
NAMES = {
    18: "CommandCenter",
    32: "SiegeTankSieged",
    33: "SiegeTank",
    48: "Marine",
    49: "Reaper",
    51: "Marauder",
    55: "Banshee",
    311: "Adept",
    74: "Stalker",
    77: "Sentry",
    73: "Zealot",
    105: "Zergling",
    107: "Hydralisk",
    110: "Roach",
}


def check_positions(game, drill, key):
    if game["bases"]["1"] != [drill.race[0], *drill.home]:
        raise ValueError("unexpected start")
    # Assign each birth only once, even when adjacent spawn areas overlap.
    remaining = list(game["born"])
    remaining.extend(row[:6] for row in game.get("buildings", ()))
    for w in drill.waves(key):
        x0 = w["dx"] + drill.home[0] + 0.5
        y0 = w["dy"] + drill.home[1] + 0.5
        for _ in range(w["count"]):
            candidates = (
                (max(abs(x - x0), abs(y - y0)), i)
                for i, (tick, side, name, x, y, _) in enumerate(remaining)
                if x is not None
                and tick == w["tick"] + 1
                and side == (1 if w["ally"] else 2)
                and name == NAMES[w["kind"]]
            )
            distance, index = min(candidates, default=(float("inf"), -1))
            if distance > 4:
                raise ValueError(f"missing wave {w} in {key}")
            remaining.pop(index)


def support_contact(observations, losses):
    """Compare the first Roach loss with the first nearby Zergling observation."""
    # Use proximity to the mobile defense as a proxy for arrival. A nearby
    # Zergling can still be on the other side of an obstacle or out of reach.
    arrival = None
    for frame in observations:
        units = frame.get("units", ())
        defenders = [u[3:5] for u in units if u[1] and u[2] in (105, 107, 110)]
        if any(
            math.dist(u[3:5], pos) <= 8
            for u in units
            if not u[1] and u[2] == 105
            for pos in defenders
        ):
            arrival = frame["tick"]
            break
    deaths = [t for t, side, kind, *_ in losses if side == 1 and kind == "Roach"]
    return {
        "first_roach_loss": min(deaths, default=None),
        "first_ling_near_defenders": arrival,
        "roach_losses_before_support": sum(t < arrival for t in deaths)
        if arrival is not None
        else None,
    }


def rally_contact(observations, losses):
    """Use cooldown resets as firing evidence, with a separate tracker death clock."""
    fired = {}
    cooldowns = {}
    for frame in observations:
        for tag, enemy, kind, _, _, _, cooldown, *_ in frame.get("units", ()):
            if enemy or kind != 110:
                continue
            if tag in cooldowns and cooldown > cooldowns[tag]:
                fired.setdefault(tag, frame["tick"])
            cooldowns[tag] = cooldown
    death = min(
        (t for t, side, kind, *_ in losses if side == 1 and kind == "Roach"),
        default=None,
    )
    return {
        "first_shot_loops": sorted(fired.values()),
        "first_roach_loss": death,
        "shooters_before_first_loss": sum(
            death is None or t < death for t in fired.values()
        ),
    }


def column_change(before, after, start):
    """The first intervention can be either an escort or a mode change."""
    source = ARMY_SOURCE
    for left, right in zip(before, after, strict=True):
        if left["commands"] != right["commands"]:
            old, new = (
                [c for c in frame["commands"] if c["source"] == SIEGE_SOURCE]
                for frame in (left, right)
            )
            if old != new:
                source = SIEGE_SOURCE
            break
    # Still reject mixed interventions, unrelated commands or drift in vision.
    result = first_change(before, after, start, source=source)
    return result | {"source": source if result["tick"] is not None else None}


def advance_change(before, after, start):
    """Separate a Tank's choice of route or Siege from a joint formation change."""
    result = first_change(before, after, start, source=(ARMY_SOURCE, SIEGE_SOURCE))
    actors = result["actors"]
    sources = sorted(
        {
            actor[arm]["source"]
            for actor in actors
            for arm in ("solo", "group")
            if actor[arm] is not None
        }
    )
    if not actors:
        decision = None
    elif len(sources) == 1:
        decision = "deployment" if sources == [SIEGE_SOURCE] else "army"
    elif all(is_tank_handoff(actor) for actor in actors):
        decision = "tank_handoff"
    else:
        decision = "joint"
    return result | {"sources": sources, "decision": decision}


def is_tank_handoff(actor):
    if actor["unit"][2] != 33 or not actor["solo"] or not actor["group"]:
        return False
    old, new = actor["solo"], actor["group"]
    route, siege = (old, new) if old["source"] == ARMY_SOURCE else (new, old)
    return (
        siege["source"] == SIEGE_SOURCE
        and siege["ability"] == 388
        and route["source"] == ARMY_SOURCE
        and route["ability"] in (16, 23)
        and route["point"] is not None
    )


def tank_deployments(observations):
    """Track accepted orders, sampled forms, shot cues and site changes by tag."""

    def support(tank, infantry):
        return sum(math.dist(tank[3:5], pos) <= 12 for pos in infantry)

    rows = []
    active = {}
    packed = {}
    previous = {}
    previous_tick = None
    for frame in observations:
        tick = frame["tick"]
        units = frame.get("units", ())
        tanks = {u[0]: u for u in units if not u[1] and u[2] in (32, 33) and u[5] > 0}
        infantry = [
            u[3:5] for u in units if not u[1] and u[2] in (48, 50, 51) and u[5] > 0
        ]

        for tag in list(active):
            tank = tanks.get(tag)
            if not tank:
                del active[tag]
                continue
            row = active[tag]
            if tank[2] == 33:
                if row["first_sieged"] is not None:
                    row["first_mobile_again"] = tick
                    packed[tag] = active.pop(tag)
                continue
            if row["first_sieged"] is None:
                row["first_sieged"] = tick
            if (
                previous_tick == tick - 4
                and tag in previous
                and previous[tag][2] == 32
                and tank[6] > previous[tag][6] + COOLDOWN_RISE
            ):
                row["shot_cues"] += 1
                if row["first_sieged_shot"] is None:
                    row["first_sieged_shot"] = tick
                    row["infantry_at_first_sieged_shot"] = support(tank, infantry)
        for command in frame["commands"]:
            if command["ability"] not in (388, 390) or command["code"] != 1:
                continue
            for tag in command["tags"]:
                if tag not in tanks:
                    continue
                if command["ability"] == 390:
                    if tag in active and active[tag]["unsiege_order"] is None:
                        active[tag]["unsiege_order"] = tick
                    continue
                position = tanks[tag][3:5]
                last = packed.pop(tag, None)
                row = {
                    "tag": tag,
                    "siege_order": tick,
                    "position": position,
                    "distance_from_last_site": (
                        math.dist(last["position"], position) if last else None
                    ),
                    "first_sieged": None,
                    "first_sieged_shot": None,
                    "shot_cues": 0,
                    "unsiege_order": None,
                    "first_mobile_again": None,
                    "infantry_at_siege_order": support(tanks[tag], infantry),
                    "infantry_at_first_sieged_shot": None,
                }
                rows.append(row)
                active[tag] = row
        previous, previous_tick = tanks, tick
    return rows


def review(h, key, binary, level, drill=COVER):
    construction = drill.waves is builder_drill.scenario
    errors = h["stats"]["delayed_errors"]
    if (
        h["binary_sha256"] != sha256(binary)
        or h["map_sha256"] != sha256(level)
        or h["siege"]["waves"] != drill.waves(key)
        or h["seed"] != drill.seed
        or h["loop_limit"] != drill.end
        or not (
            (h["end_tick"] == drill.end and h["result"] == "Limit")
            or (drill.start < h["end_tick"] <= drill.end and h["result"] == "Victory")
        )
        or h["race"] != drill.race
        or h["opponent"] != drill.opponent
        or bool(h.get("support_tech")) != drill.support
        or bool(h.get("wait_for_support")) != drill.wait_for_support
        or h["stats"]["rejected"]
        or (errors and not (construction and set(errors) == {builder_drill.BLOCKED}))
    ):
        raise ValueError(f"invalid drill capture for {key}")
    game = replay(h)
    check_positions(game, drill, key)
    scores = {name: score(game["kills"], i) for i, name in [(1, "us"), (2, "them")]}
    scores["march_restarts"] = list(march_restarts(h["study"]["frames"]))
    if drill.waves is ambush:
        scores["contact"] = support_contact(h["study"]["frames"], game["kills"])
    if drill.waves is rally:
        scores["contact"] = rally_contact(h["study"]["frames"], game["kills"])
    if drill is COLUMN_GUARD or drill is ADVANCE:
        scores["tank_deployments"] = tank_deployments(h["study"]["frames"])
    if construction:
        scores["construction"] = builder_drill.measure(game, frames(h), errors)
    return scores


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("arena", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("before", type=Path)
    p.add_argument("after", type=Path)
    p.add_argument("--review", action="store_true")
    mode = p.add_mutually_exclusive_group()
    p.set_defaults(suite=COVER)
    for option, drill, help_text in (
        ("--builder", BUILDER, "Protect the third base on Acropolis"),
        ("--assault", ASSAULT, "Approach hostile tanks on Ley Lines"),
        ("--ramp", RAMP, "Approach the north base on Torches"),
        ("--ambush", AMBUSH, "Reinforce a fight on Ultralove"),
        ("--rally", RALLY, "Regroup against a moving screen on Incorporeal"),
        ("--column-guard", COLUMN_GUARD, "Guard an advancing Tank column on Acropolis"),
        ("--advance", ADVANCE, "Vary infantry position and Tank support in TvP"),
    ):
        mode.add_argument(
            option, dest="suite", action="store_const", const=drill, help=help_text
        )
    p.add_argument("--cases", nargs="+")
    args = p.parse_args()
    suite = args.suite
    args.cases = args.cases or suite.cases
    if set(args.cases) - set(suite.cases):
        p.error("choose cases from " + ", ".join(suite.cases))
    root = args.output.resolve()
    level = args.arena.resolve() / "maps" / suite.level
    if len(set(args.cases)) != len(args.cases):
        p.error("duplicate cases")
    if not args.review:
        root.mkdir(parents=True, exist_ok=False)

    def run(key):
        drill = (
            replace(suite, seed=builder_drill.seed(key)) if suite is BUILDER else suite
        )
        rows = {}
        arms = []
        for name, binary in [("before", args.before), ("after", args.after)]:
            path = root / f"{key}-{name}.json"
            if args.review:
                h = json.loads(path.read_bytes())
            else:
                h = run_match(
                    binary.resolve(),
                    level,
                    drill.race,
                    drill.seed,
                    [540, 260, 900],
                    drill.opponent,
                    4,
                    drill.end,
                    gas=True,
                    expand=True,
                    support_tech=drill.support,
                    wait_for_support=drill.wait_for_support,
                    study_from=4,
                    waves=drill.waves(key),
                    replay=path.with_suffix(".SC2Replay"),
                )
                path.write_text(json.dumps(h))
            rows[name] = review(h, key, binary, level, drill)
            arms.append(h["study"]["frames"][1:])
        compare = first_change
        if suite is COLUMN_GUARD:
            compare = column_change
        elif suite is ADVANCE:
            compare = advance_change
        rows["difference"] = compare(*arms, drill.start)
        return key, rows

    with ThreadPoolExecutor(3) as pool:
        result = dict(pool.map(run, args.cases))
    (root / "results.json").write_text(json.dumps(result, indent=2))
    for key, r in result.items():
        print(
            key,
            r["difference"]["tick"],
            *[
                r[n][s]["known_value"]
                for n in ("before", "after")
                for s in ("us", "them")
            ],
        )


if __name__ == "__main__":
    main()
