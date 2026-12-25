"""Check that saving a selected unit also improved the local exchange."""

import argparse
import json
from collections import Counter, defaultdict
from pathlib import Path

from branch_drill import STEP
from native_opening import sha256
from rally_drill import END, MEET
from rally_results import outcome
from risk_pull import check
from support_risk import WINDOW


def score(row, choice):
    t = choice["tick"]
    if t + WINDOW > END:
        raise ValueError("short follow-up")
    result = outcome(row)

    def dead(tag, limit):
        return int(t < row["deaths"].get(str(tag), END + 1) <= limit)

    for key in ("risk", "wounded"):
        result[key + "_dead"] = dead(choice[key], END)
        result[key + "_dead_90"] = dead(choice[key], t + WINDOW)
    result["lost_90"] = sum(dead(k, t + WINDOW) for k in row["line"] + row["reserve"])
    result["kills_90"] = sum(dead(k, t + WINDOW) for k in row["foes"])
    return result


def summarize(captures, branches):
    sources = {sha256(p): p for p in captures}
    if not sources or len(sources) != len(captures):
        raise ValueError("missing or duplicate sources")
    settings = None
    seen = set()
    totals = defaultdict(lambda: defaultdict(Counter))
    for path in branches:
        b = json.loads(path.read_bytes())
        hashes = b["hashes"]
        source = sources.pop(hashes["capture"], None)
        if not source:
            raise ValueError("unmatched branch")
        ref = json.loads(source.read_bytes())
        case = b["case"]
        if ref["case"] != case or ref["dispatcher_sha256"] != hashes["dispatcher"]:
            raise ValueError("different drill")
        now = (
            hashes["model"],
            hashes["calibration"],
            hashes["dispatcher"],
            case["caps"],
            case["reveal"],
            ref["build"],
            ref["map_sha256"],
            ref["data_sha256"],
        )
        if settings is not None and now != settings:
            raise ValueError("inconsistent inputs")
        settings = now
        base = ref["trials"]["hold"]
        key = base["prefix"], case["delay"]
        if key in seen:
            raise ValueError("duplicate start")
        seen.add(key)
        c = b["choice"]
        if not c:
            continue
        t = c["tick"]
        if c["wounded"] == c["risk"] or set(b["trials"]) != {"wounded", "risk"}:
            raise ValueError("expected different single unit pulls")
        for arm, row in {"hold": base, **b["trials"]}.items():
            if arm != "hold":
                check(base, row, t)
                if not any(
                    cmd["ability"] == 16
                    and cmd["units"] == [c[arm]]
                    and (cmd["x"], cmd["y"]) == MEET
                    and not cmd["queued"]
                    for at, batch in row["commands"]
                    if at == t + 2 * STEP
                    for cmd in batch
                ):
                    raise ValueError("missing withdrawal")
            values = score(row, c)
            for group in ("all", case["matchup"]):
                totals[group][arm].update(values)
    if sources:
        raise ValueError("missing branch reports")
    return {"cases": len(seen), "totals": totals}


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("captures", type=Path)
    p.add_argument("branches", type=Path)
    args = p.parse_args()
    print(
        json.dumps(
            summarize(
                sorted(args.captures.glob("*.json")),
                sorted(args.branches.glob("*.json")),
            ),
            indent=2,
        )
    )
