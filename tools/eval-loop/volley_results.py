"""Compare verified Roach branches. Count each starting position once per response."""

import argparse
import json
from collections import defaultdict
from pathlib import Path

from volley_choice import ACTIONS, STEP, measure


def verify(report):
    case = report["case"]
    trials = report["trials"]
    if set(trials) != set(ACTIONS):
        raise ValueError("incomplete set of orders")
    control = trials["keep"]
    actors = control["actors"]
    enemies = control["enemies"]
    target = control["target"]
    initial = control["frames"]["0"]
    expected = {
        "keep": [],
        "point": [[actors, 23, initial[str(target)][2:4]]],
        "single": [[actors[:1], 23, target]],
        "focus": [[actors, 23, target]],
    }
    for name, trial in trials.items():
        if (
            any(
                trial[k] != control[k]
                for k in ("prefix", "actors", "enemies", "target")
            )
            or trial["frames"]["0"] != initial
        ):
            raise ValueError("unmatched pre-order state")
        if trial["orders"] != expected[name]:
            raise ValueError(f"unexpected input for {name}")
        frames = {
            int(t): {int(tag): u for tag, u in frame.items()}
            for t, frame in trial["frames"].items()
        }
        if set(frames) != set(range(0, case["horizon"] + STEP, STEP)):
            raise ValueError("incomplete trial")
        deaths = {int(tag): t for tag, t in trial["deaths"].items()}
        if measure(frames, deaths, actors, enemies, target) != trial["result"]:
            raise ValueError("recorded result differs from observations")
    return trials


def compare(cases):
    complete = [
        t for t in cases if all(r["result"]["net"] is not None for r in t.values())
    ]
    result = {}
    for name in ACTIONS:
        rows = [t[name]["result"] for t in cases]
        result[name] = {
            "target_kills": sum(r["target_death"] is not None for r in rows),
            "kills": sum(r["kills"] for r in rows),
            "lost": sum(r["lost"] for r in rows),
            "shots": sum(r["shots"] for r in rows),
            "first_shot_loops": [r["first_shot"] for r in rows],
            "net_health": sum(t[name]["result"]["net"] for t in complete)
            if complete
            else None,
            "same_frames_as_keep": sum(
                t[name]["frames"] == t["keep"]["frames"] for t in cases
            ),
        }
    return {"cases": len(cases), "complete_health": len(complete), "results": result}


def summarize(reports):
    starts = {}
    groups = defaultdict(list)
    for report in reports:
        case = report["case"]
        trials = verify(report)
        key = tuple(
            sorted(
                (k, v) for k, v in case.items() if k not in ("retreat", "counterfire")
            )
        )
        start = starts.setdefault(key, {})
        response = (case["retreat"], case.get("counterfire", False))
        if response in start:
            raise ValueError("duplicate response")
        evidence = (report["build"], report["map_sha256"], trials["keep"]["prefix"])
        if start and evidence != next(iter(start.values())):
            raise ValueError("different start across opponent responses")
        start[response] = evidence
        groups[(case["hp"], *response)].append(trials)
    if not starts or any(
        set(s) != set(next(iter(starts.values()))) for s in starts.values()
    ):
        raise ValueError("unbalanced opponent responses")
    return {
        "starts": len(starts),
        "groups": [
            {"hp": hp, "retreat": retreat, "counterfire": counter, **compare(g)}
            for (hp, retreat, counter), g in sorted(groups.items())
        ],
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", nargs="+", type=Path)
    args = parser.parse_args()
    print(
        json.dumps(
            summarize(json.loads(p.read_bytes()) for p in args.reports), indent=2
        )
    )
