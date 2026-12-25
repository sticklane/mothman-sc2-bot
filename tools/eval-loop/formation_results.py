"""Compare SC2 formation trials with their own unchanged attack orders."""

import argparse
import json
from pathlib import Path
from statistics import mean, median

from formation_drill import ARMS, END, STEP


def metrics(trial, delay):
    at = trial["at"]
    a, b = map(str, (trial["lead"], trial["relief"]))
    frames = {int(t) - at: f for t, f in trial["frames"].items()}
    if frames[0][a][2] <= frames[0][b][2]:
        raise ValueError("ranks already inverted at the first attack")

    def shots(k):
        return [
            t
            for t in range(STEP, min(END, max(frames)) + 1, STEP)
            if k in frames[t]
            and k in frames[t - STEP]
            and frames[t][k][1] > frames[t - STEP][k][1]
        ]

    lead = shots(a)
    until = frames[delay]
    checks = trial["checks"]
    if a not in until or b not in until:
        raise ValueError("missing position at reissue")
    later = frames[lead[0]] if lead else {}
    return {
        "ahead_at_next_shot": later[b][2] > later[a][2] if b in later else None,
        "passed": until[b][2] > until[a][2],
        "both_moved": until[b][2] > frames[0][b][2] and until[a][2] < frames[0][a][2],
        "depth_change": (until[b][2] - until[a][2])
        - (frames[0][b][2] - frames[0][a][2]),
        "next_shot": lead[0] if lead else None,
        "rear_ready": frames[0][b][1] == 0,
        "shots48": checks["48"]["shots"],
        "net48": checks["48"]["net"],
        "net120": checks[str(END)]["net"],
    }


def paired(path):
    game = json.loads(path.read_bytes())
    rows = game.pop("trials")
    base = rows["stay"]
    if set(rows) != set(ARMS):
        raise ValueError("incomplete treatment set")
    for trial in rows.values():
        if trial["at"] != base["at"] or any(
            trial["frames"][t] != r
            for t, r in base["frames"].items()
            if int(t) <= base["at"]
        ):
            raise ValueError("different lead-in")
    control = metrics(base, game["delay"])
    for arm, trial in rows.items():
        result = metrics(trial, game["delay"])
        diff = {
            k: result[k] - control[k] if None not in (result[k], control[k]) else None
            for k in ("next_shot", "shots48", "net48", "net120")
        }
        yield dict(**game, arm=arm, **result, delta=diff)


def summary(rows):
    stats = {
        "cases": len(rows),
        "ahead_at_next_shot": sum(r["ahead_at_next_shot"] is True for r in rows),
        "passed": sum(r["passed"] for r in rows),
        "exchanged": sum(r["passed"] and r["both_moved"] for r in rows),
    }
    for key in ("next_shot", "shots48", "net48", "net120"):
        values = [r["delta"][key] for r in rows if r["delta"][key] is not None]
        stats[key] = {
            "n": len(values),
            "higher": sum(d > 0 for d in values),
            "lower": sum(d < 0 for d in values),
            "mean": mean(values) if values else None,
            "median": median(values) if values else None,
        }
    return stats


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("folder", type=Path)
    args = p.parse_args()
    cases = [row for path in sorted(args.folder.glob("*.json")) for row in paired(path)]
    if not cases:
        p.error("No trial files")
    print(
        json.dumps(
            {
                "rows": cases,
                "results": {
                    f"{arm}-{delay}": summary(
                        [r for r in cases if r["arm"] == arm and r["delay"] == delay]
                    )
                    for arm in ARMS
                    for delay in (4, 12)
                },
            }
        )
    )
