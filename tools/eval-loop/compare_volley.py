"""Compare two scheduled SC2 policies from identical observed openings."""

import argparse
import json
from collections import Counter, defaultdict
from pathlib import Path

from first_attack import FORCES, STEP
from first_attack_results import summarize
from target_switches import Unit, confirmed_switches


def commands(trial):
    # Setup consumes two observations before the first command.
    result = {}
    for tick, batch in trial["controller"]:
        t = tick - 2 * STEP
        if (
            t in result
            or str(t) not in trial["frames"]
            or str(t + STEP) not in trial["frames"]
        ):
            raise ValueError("unexpected dispatch tick")
        result[t] = batch
    return result


def divergence(a, b):
    if any(a[key] != b[key] for key in ("prefix", "prediction", "groups", "choices")):
        raise ValueError("different release")
    x, y = commands(a), commands(b)
    for t in sorted(map(int, a["frames"])):
        if a["frames"][str(t)] != b["frames"][str(t)]:
            raise ValueError("observations diverged before the first changed input")
        if x.get(t) != y.get(t):
            return t
    if a["deaths"] != b["deaths"]:
        raise ValueError("same commands with different deaths")
    return None


def counters(mu, trial):
    us, front, rear = trial["groups"]
    actor, _, (near, _), (far, _) = FORCES[mu]
    kinds = {
        tag: kind
        for group, kind in ((us, actor), (front, near), (rear, far))
        for tag in group
    }
    issued = commands(trial)
    frames = {}
    for t in sorted(map(int, trial["frames"])):
        positions = {
            int(tag): Unit(int(tag) not in us, kinds[int(tag)], hp, cd, target)
            for tag, (hp, cd, _, _, target) in trial["frames"][str(t)].items()
        }
        # ScheduledGuards rejects any failed SC2 receipt before saving the trial.
        orders = [
            {
                "tags": c["units"],
                "target": c["target"],
                "queue": c["queued"],
                "ability": c["ability"],
                "code": 1,
            }
            for c in issued.get(t, ())
        ]
        frames[t] = positions, orders
    switched, uncertain, reversed_orders, _ = confirmed_switches(frames, 2 * STEP)
    end = trial["checks"][str(max(frames))]
    alive = end["lost"] < len(us)
    return Counter(
        starts=1,
        units=len(us),
        lost=end["lost"],
        wiped=int(not alive),
        cleared=int(alive and end["kills"] == len(front + rear)),
        taken=end["taken"],
        shots=end["shots"],
        commands=sum(map(len, issued.values())),
        switches=len(switched),
        unconfirmed=len(uncertain),
        reversals=len(reversed_orders),
    )


def compare(before, after, arm):
    if not before or before.keys() != after.keys():
        raise ValueError("need the same nonempty set of cases")
    for batch in (before, after):
        summarize(batch.values())
    totals = defaultdict(lambda: defaultdict(Counter))
    pairs = []
    for key in sorted(before):
        l, r = before[key], after[key]
        if not l["dispatcher_sha256"] or not r["dispatcher_sha256"]:
            raise ValueError("need scheduled trials")
        for field in ("map_sha256", "model_sha256", "data_sha256", "build"):
            if l[field] != r[field]:
                raise ValueError(f"different {field}")

        def scenario(report):
            return {
                k: v for k, v in report["case"].items() if k != "intercept_banelings"
            }

        if scenario(l) != scenario(r):
            raise ValueError("different scenario or caps")
        mu = l["case"]["matchup"]
        a, b = l["trials"]["native"], r["trials"][arm]
        changed = divergence(a, b)
        left, right = counters(mu, a), counters(mu, b)
        group = totals[mu]
        group["before"].update(left)
        group["after"].update(right)
        group["pairs"].update(
            changed=int(changed is not None),
            fewer_deaths=int(right["lost"] < left["lost"]),
            more_deaths=int(right["lost"] > left["lost"]),
        )
        pairs.append(
            {
                "case": key,
                "matchup": mu,
                "first_change": changed,
                "before": left,
                "after": right,
            }
        )
    return {
        "dispatcher_sha256": [l["dispatcher_sha256"], r["dispatcher_sha256"]],
        "arm": arm,
        "caps": l["case"]["caps"],
        "totals": totals,
        "cases": pairs,
    }


def read(folder):
    return {p.stem: json.loads(p.read_bytes()) for p in folder.glob("*.json")}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("--arm", choices=("native", "intercept"), default="native")
    args = parser.parse_args()
    print(json.dumps(compare(read(args.before), read(args.after), args.arm), indent=2))
