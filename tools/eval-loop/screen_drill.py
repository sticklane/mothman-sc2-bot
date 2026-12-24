"""Compare escort and assault decisions on fixed SC2 encounters."""

import argparse
import json
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, replace
from pathlib import Path

import builder_drill
from assault_study import frames, replay, score
from cohesion_review import first_change
from native_match import run_match
from native_opening import sha256
from reinforcement_drill import march_restarts

CASES = ("column", "near", "back", "thin", "mass", "light", "solo", "none", "far")
LEVEL = "UltraloveAIE_v2.SC2Map"
START = 400
END = 1120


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
    False,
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
    32: "SiegeTankSieged",
    33: "SiegeTank",
    48: "Marine",
    311: "Adept",
    74: "Stalker",
    73: "Zealot",
    105: "Zergling",
    110: "Roach",
}


def check_positions(game, drill, key):
    if game["bases"]["1"] != [drill.race[0], *drill.home]:
        raise ValueError("unexpected start")
    # Assign each birth only once, even when adjacent spawn areas overlap.
    remaining = list(game["born"])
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
        or bool(h.get("wait_for_support")) != drill.support
        or h["stats"]["rejected"]
        or (errors and not (construction and set(errors) == {builder_drill.BLOCKED}))
    ):
        raise ValueError(f"invalid drill capture for {key}")
    game = replay(h)
    check_positions(game, drill, key)
    scores = {name: score(game["kills"], i) for i, name in [(1, "us"), (2, "them")]}
    scores["march_restarts"] = list(march_restarts(h["study"]["frames"]))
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
    mode.add_argument(
        "--builder", action="store_true", help="Protect the third base on Acropolis"
    )
    mode.add_argument(
        "--assault", action="store_true", help="Approach hostile tanks on Ley Lines"
    )
    p.add_argument("--cases", nargs="+")
    args = p.parse_args()
    suite = BUILDER if args.builder else ASSAULT if args.assault else COVER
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
        drill = replace(suite, seed=builder_drill.seed(key)) if args.builder else suite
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
                    wait_for_support=drill.support,
                    study_from=4,
                    waves=drill.waves(key),
                    replay=path.with_suffix(".SC2Replay"),
                )
                path.write_text(json.dumps(h))
            rows[name] = review(h, key, binary, level, drill)
            arms.append(h["study"]["frames"][1:])
        rows["difference"] = first_change(*arms, drill.start)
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
