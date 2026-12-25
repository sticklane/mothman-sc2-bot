"""Compare verified ranged branches. Count each starting position once per response."""

import argparse
import json
from collections import defaultdict
from pathlib import Path

from volley_choice import OBSERVE, RELEASE, STEP, alternatives, measure


def first_change(trials):
    """Require equal observed combat through the first different guard command."""
    before, after = trials["before"], trials["after"]
    a, b = dict(before["orders"]), dict(after["orders"])
    tick = next((t for t in sorted(a.keys() | b.keys()) if a.get(t) != b.get(t)), None)
    if before.get("start_tick") != after.get("start_tick"):
        raise ValueError("different trial clocks")
    start = before.get("start_tick", 24)
    if any(
        frame != after["frames"][t]
        for t, frame in before["frames"].items()
        if tick is None or int(t) + start <= tick
    ):
        raise ValueError("frame divergence before guard order")
    return tick


def verify(report):
    case = report["case"]
    trials = report["trials"]
    extended = case.get("commitment", False)
    delay = OBSERVE if extended else 0
    guards = "binaries" in report
    if set(trials) != ({"before", "after"} if guards else set(alternatives(extended))):
        raise ValueError("incomplete set of orders")
    control = trials["before" if guards else "keep"]
    actors = control["actors"]
    enemies = control["enemies"]
    target = control["target"]
    initial = control["frames"][str(delay)]
    if extended and not control.get("decision"):
        raise ValueError("missing decision evidence")
    expected = {
        "keep": [],
        "point": [[actors, 23, initial[str(target)][2:4]]],
        "single": [[actors[:1], 23, target]],
        "focus": [[actors, 23, target]],
        "pair": [[actors[:2], 23, target]],
        "release": [[actors, 23, target]],
    }
    for name, trial in trials.items():
        if (
            any(
                trial[k] != control[k]
                for k in ("prefix", "actors", "enemies", "target")
            )
            or trial.get("decision") != control.get("decision")
            or any(
                trial["frames"][str(t)] != control["frames"][str(t)]
                for t in range(0, delay + 1, STEP)
            )
        ):
            raise ValueError("unmatched pre-order state")
        if not guards and trial["orders"] != expected[name]:
            raise ValueError(f"unexpected input for {name}")
        frames = {
            int(t): {int(tag): u for tag, u in frame.items()}
            for t, frame in trial["frames"].items()
        }
        if set(frames) != set(range(0, case["horizon"] + STEP, STEP)):
            raise ValueError("incomplete trial")
        expected_end = []
        if name == "release":
            live = [tag for tag in actors if tag in frames[delay + RELEASE]]
            if live:
                expected_end = [[live, 23, [86, 90]]]
            if any(
                trial["frames"][str(t)] != trials["focus"]["frames"][str(t)]
                for t in range(0, delay + RELEASE + 1, STEP)
            ):
                raise ValueError("different states before release")
        if trial.get("follow_up", []) != expected_end:
            raise ValueError("unexpected release order")
        deaths = {int(tag): t for tag, t in trial["deaths"].items()}
        if measure(frames, deaths, actors, enemies, target) != trial["result"]:
            raise ValueError("recorded result differs from observations")
    if guards:
        first_change(trials)
    return trials


def compare(cases):
    complete = [
        t for t in cases if all(r["result"]["net"] is not None for r in t.values())
    ]
    result = {}
    baseline = "before" if "before" in cases[0] else "keep"
    for name in cases[0]:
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
            f"same_frames_as_{baseline}": sum(
                t[name]["frames"] == t[baseline]["frames"] for t in cases
            ),
        }
    summary = {"cases": len(cases), "complete_health": len(complete), "results": result}
    if baseline == "before":
        summary["changed_orders"] = sum(first_change(t) is not None for t in cases)
        for name, stats in result.items():
            stats["group_commands"] = sum(
                len(batch) for t in cases for _, batch in t[name]["orders"]
            )
    return summary


def summarize(reports):
    starts = {}
    groups = defaultdict(list)
    settings = None
    for report in reports:
        case = {
            "commitment": False,
            "unit": "Roach",
            "ranged_volley": False,
            **report["case"],
        }
        trials = verify(report)
        config = (
            case.get("commitment", False),
            case.get("horizon"),
            case.get("unit", "Roach"),
            report.get("binaries"),
            case.get("ranged_volley", False),
        )
        if settings is not None and config != settings:
            raise ValueError("different timing or orders")
        settings = config
        key = tuple(
            sorted(
                (k, v) for k, v in case.items() if k not in ("retreat", "counterfire")
            )
        )
        start = starts.setdefault(key, {})
        response = (case["retreat"], case.get("counterfire", False))
        if response in start:
            raise ValueError("duplicate response")
        baseline = "before" if "binaries" in report else "keep"
        evidence = (report["build"], report["map_sha256"], trials[baseline]["prefix"])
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
        "decision_delay": OBSERVE if settings[0] else 0,
        "horizon": settings[1],
        "unit": settings[2],
        "binaries": settings[3],
        "ranged_volley": settings[4],
        "overall": compare([case for group in groups.values() for case in group]),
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
