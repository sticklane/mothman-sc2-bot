"""Check whether infantry regroup despite a nearby tank covering their contact."""

import argparse
import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from assault_study import replay, score
from cohesion_review import first_change
from native_match import run_match
from native_opening import sha256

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


def review(h, key, binary, level):
    if (
        h["binary_sha256"] != sha256(binary)
        or h["map_sha256"] != sha256(level)
        or h["siege"]["waves"] != scenario(key)
        or h["seed"] != 5227978
        or h["end_tick"] != END
        or h["race"] != "Terran"
        or h["opponent"] != "Protoss"
        or not h.get("support_tech")
        or not h.get("wait_for_support")
        or h["stats"]["rejected"]
        or h["stats"]["delayed_errors"]
    ):
        raise ValueError(f"invalid drill capture for {key}")
    game = replay(h)
    if game["bases"]["1"] != ["T", 141, 137]:
        raise ValueError("unexpected start")
    for wave in scenario(key):
        count = sum(
            t == wave["tick"] + 1
            and side == (1 if wave["ally"] else 2)
            and name
            == {
                32: "SiegeTankSieged",
                33: "SiegeTank",
                48: "Marine",
                311: "Adept",
                74: "Stalker",
                73: "Zealot",
            }[wave["kind"]]
            and abs(x - wave["dx"] - 141.5) <= 4
            and abs(y - wave["dy"] - 137.5) <= 4
            for t, side, name, x, y, _ in game["born"]
            if x is not None
        )
        if count < wave["count"]:
            raise ValueError(f"missing wave {wave} in {key}")
    return {name: score(game["kills"], i) for i, name in [(1, "us"), (2, "them")]}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("arena", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("before", type=Path)
    p.add_argument("after", type=Path)
    p.add_argument("--review", action="store_true")
    p.add_argument("--cases", nargs="+", choices=CASES, default=CASES)
    args = p.parse_args()
    root = args.output.resolve()
    level = args.arena.resolve() / "maps" / LEVEL
    if len(set(args.cases)) != len(args.cases):
        p.error("duplicate cases")
    if not args.review:
        root.mkdir(parents=True, exist_ok=False)

    def run(key):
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
                    "Terran",
                    5227978,
                    [540, 260, 900],
                    "Protoss",
                    4,
                    END,
                    gas=True,
                    expand=True,
                    support_tech=True,
                    wait_for_support=True,
                    study_from=4,
                    waves=scenario(key),
                    replay=path.with_suffix(".SC2Replay"),
                )
                path.write_text(json.dumps(h))
            rows[name] = review(h, key, binary, level)
            arms.append(h["study"]["frames"][1:])
        rows["difference"] = first_change(*arms, START)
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
