"""Compare the same arms over distinct starts. Never infer deaths from lost vision."""

import argparse
import json
from collections import defaultdict
from pathlib import Path
from statistics import median

from first_attack import HORIZON, RESET, STEP, checkpoints
from volley_choice import measure


def verify(report):
    trials = report["trials"]
    control = next(iter(trials.values()))
    if report["reset"] != RESET:
        raise ValueError("different observation window")
    ticks = checkpoints(
        report.get("motion_sha256"), report.get("case", {}).get("follow")
    )
    horizon = max(ticks)
    for r in trials.values():
        if (
            any(
                r[k] != control[k]
                for k in ("prefix", "prediction", "choices", "groups")
            )
            or r["frames"]["0"] != control["frames"]["0"]
        ):
            raise ValueError("different starts")
        us, front, back = r["groups"]
        frames = {
            int(t): {int(k): u for k, u in f.items()} for t, f in r["frames"].items()
        }
        deaths = {int(k): t for k, t in r["deaths"].items()}
        if set(frames) != set(range(0, horizon + STEP, STEP)):
            raise ValueError("incomplete frames")
        for t in ticks:
            cut = {k: v for k, v in frames.items() if k <= t}
            result = measure(
                cut,
                {k: v for k, v in deaths.items() if v <= t},
                us,
                front + back,
                r["choices"]["rank"],
            )
            if result != r["checks"][str(t)] or result["taken"] is None:
                raise ValueError("inconsistent outcome or missing friendly unit")
        if r.get("handoff") is not None:
            for tick, commands in r["controller"]:
                for command in commands:
                    if any(
                        r["handoff"][str(tag)] > tick - 2 * STEP
                        for tag in command["units"]
                    ):
                        raise ValueError("Rust order before handoff")
    if "local" in trials:
        for arm, choice in (("local", "support"), ("confirmed", "rank")):
            r = trials[arm]
            us, front, back = r["groups"]
            target = r["choices"][choice]
            allowed = front if target in front else back
            tags = [k for group, _, _ in r["initial"] for k in group]
            if (
                sorted(tags) != sorted(us)
                or target not in allowed
                or any(
                    ability != 23 or victim not in allowed
                    for _, ability, victim in r["initial"]
                )
            ):
                raise ValueError("wrong type or incomplete opening assignment")
        if (
            control["choices"]["rank"] == control["choices"]["support"]
            and trials["local"] != trials["confirmed"]
        ):
            raise ValueError("same choice did not reproduce")
    if "brief" in trials:
        brief = trials["brief"]
        for arm in ("split", "adaptive", "confirmed"):
            if arm not in trials:
                continue
            other = trials[arm]
            if (
                other["initial"] != brief["initial"]
                or other["frames"][str(STEP)] != brief["frames"][str(STEP)]
            ):
                raise ValueError("different opening before handoff")
    return control["prefix"]


def summarize(reports):
    signature = None
    seen = set()
    grouped = defaultdict(list)
    for report in reports:
        now = (
            tuple(
                report.get(k)
                for k in (
                    "build",
                    "map_sha256",
                    "model_sha256",
                    "motion_sha256",
                    "data_sha256",
                    "guards_sha256",
                    "dispatcher_sha256",
                )
            ),
            report["case"].get("caps"),
            bool(report["case"].get("follow")),
            sorted(report["trials"]),
        )
        if signature and signature != now:
            raise ValueError("different engine, map, policies or arms")
        signature = now
        case = report["case"]
        response = (
            "feint"
            if case.get("feint")
            else "withdraw"
            if case["retreat"]
            else "advance"
        )
        if case.get("press"):
            response += "_press"
        if case.get("rear_count"):
            response += f"_rear_{case['rear_count']}"
        key = (case["matchup"], response, verify(report))
        if key in seen:
            raise ValueError("duplicate start and response")
        seen.add(key)
        for name, r in report["trials"].items():
            grouped[(key[0], response, name)].append(r)
    rows = []
    for (matchup, response, name), rs in sorted(grouped.items()):
        horizon = max(map(int, rs[0]["checks"]))
        end = [r["checks"][str(horizon)] for r in rs]
        shots = [e["first_shot"] for e in end if e["first_shot"] is not None]
        missing = sum(
            any(
                str(k) not in r["frames"][str(RESET)]
                and r["deaths"].get(str(k), HORIZON) > RESET
                for k in r["groups"][2]
            )
            for r in rs
        )
        rows.append(
            {
                "matchup": matchup,
                "response": response,
                "arm": name,
                "starts": len(rs),
                "horizon": horizon,
                "lost": sum(e["lost"] for e in end),
                "taken": sum(e["taken"] for e in end),
                "first_shot_median": median(shots) if shots else None,
                "never_fired": len(rs) - len(shots),
                "shots_by_reset": sum(r["checks"][str(RESET)]["shots"] for r in rs),
                "missing_rear_at_reset": missing,
                "missing_enemy_at_end": sum(e["net"] is None for e in end),
            }
        )
    return rows


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("reports", type=Path, nargs="+")
    print(
        json.dumps(
            summarize(json.loads(path.read_bytes()) for path in p.parse_args().reports),
            indent=2,
        )
    )
