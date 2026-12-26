"""Rank later supply blocks in a maxout matrix and its sibling case traces."""

import argparse
import json
from collections import Counter, defaultdict
from pathlib import Path

from maxout_review import (
    STEP,
    SUPPLY,
    _at_cap,
    _checkpoints,
    _funding,
    _intervals,
    _mineral_ledger,
    _production_availability,
)


def competing_abilities(span, race, frames, ledger, receipts):
    """Find single receipts whose credit could cover the supply deadline.

    Freeze other spending, mineral income, demand and provider lead. Look
    back one observed provider lead from the deadline, as in the site audit.
    The previous provider is needed for the recorded supply timeline.
    """
    funding = span.get("funding")
    if funding is None:
        return set()
    _, ability, _, provider, _ = SUPPLY[race]
    deadline, order = span["deadline"], span["order"]
    if (
        span.get("source") != provider.decode()
        or ledger is None
        or type(order) is not int
        or type(deadline) is not int
        or any(t % STEP for t in (deadline, order))
        or not 0 <= deadline < order < span["end"]
        or deadline != order - span["loops"]
        or frames[span["end"] // STEP]["cap"] <= span["cap"]
        or len(receipts.get(order, ())) != 1
        or receipts[order][0]["ability"] != ability
        or _funding(span, frames, ledger, receipts) != funding
    ):
        raise ValueError("provider funding disagrees with the case trace")
    if funding["margin"] >= 0:
        return set()

    price = funding["cost"]
    ticks = range(deadline, order, STEP)
    shortfalls = [(t, price - ledger[t][1]) for t in ticks if ledger[t][1] < price]
    first_shortage = shortfalls[0][0]
    needed = max(shortfall for _, shortfall in shortfalls)
    lookback = max(0, deadline - (span["end"] - order))
    return {
        orders[0]["ability"]
        for tick, orders in receipts.items()
        if lookback <= tick <= first_shortage
        and len(orders) == 1
        and len(orders[0]["actors"]) == 1
        and orders[0]["ability"] != ability
        and ledger[tick][0] >= needed
    }


def _case_spans(case, trace):
    host = trace["host"]
    race = host["race"]
    fields = ("id", "profile", "race", "opponent", "policy")
    if (
        any(case[key] != trace["case"][key] for key in fields)
        or any(
            case[key] != trace[key]
            for key in ("binary_sha256", "replay_sha256", "map_sha256")
        )
        or any(case[key] != host[key] for key in ("race", "seed", "end_tick"))
    ):
        raise ValueError("matrix metadata disagrees with the case trace")

    frames = _checkpoints(host)
    first = next(
        (f["tick"] for f in frames if f["cap"] > frames[0]["cap"]), host["end_tick"]
    )
    expected = _intervals(
        frames, lambda f, _: f["tick"] >= first and _at_cap(f), lambda f: f["cap"]
    )
    spans = case["later_supply"]
    keys = ("start", "end", "loops")
    if len(spans) != len(expected) or any(
        tuple(span[k] for k in (*keys, "cap"))
        != tuple(ref[k] for k in (*keys, "group"))
        for span, ref in zip(spans, expected)
    ):
        raise ValueError("later supply intervals disagree with the case trace")

    ledger = _mineral_ledger(host, frames)
    receipts = defaultdict(list)
    for receipt in host.get("purchases", ()):
        if receipt["result"] == 1:
            tick = receipt["tick"]
            if type(tick) is not int or tick % STEP or not 0 <= tick < host["end_tick"]:
                raise ValueError("accepted receipt outside the decision grid")
            receipts[tick].append(receipt)

    for span in spans:
        active = STEP * sum(
            worker or army
            for worker, army, _ in (
                _production_availability(frame, race)
                for frame in frames[span["start"] // STEP : span["end"] // STEP]
            )
        )
        yield span, active, competing_abilities(span, race, frames, ledger, receipts)


def report(matrix_path):
    """Read matrix.json and sibling traces, returning race/cap rows by ready time."""
    totals = defaultdict(Counter)
    abilities = defaultdict(Counter)
    seen = set()
    for case in json.loads(matrix_path.read_bytes()):
        name = case["id"]
        if not isinstance(name, str) or Path(name).name != name or name in seen:
            raise ValueError(f"invalid or repeated case id {name!r}")
        seen.add(name)
        trace = json.loads(matrix_path.with_name(f"{name}.json").read_bytes())
        case_ready = Counter()
        try:
            for span, ready, competitors in _case_spans(case, trace):
                key = case["race"], span["cap"]
                totals[key].update(
                    capped=span["loops"],
                    ready=ready,
                    ready_spans=int(ready > 0),
                    credit_ready=ready * bool(competitors),
                )
                case_ready[key] += ready
                if ready:
                    abilities[key].update({ability: ready for ability in competitors})
            if (
                sum(case_ready.values())
                != case["production_readiness"]["later_cap_ready_loops"]
            ):
                raise ValueError("later ready loops disagree with the matrix")
        except (ValueError, KeyError, TypeError) as exc:
            raise ValueError(f"{name}: {exc}") from exc
        for key in case_ready:
            totals[key]["ready_cases"] += bool(case_ready[key])

    return [
        dict(
            race=race,
            cap=cap,
            **totals[race, cap],
            abilities=sorted(
                abilities[race, cap].items(), key=lambda item: (-item[1], item[0])
            ),
        )
        for race, cap in sorted(totals, key=lambda key: (-totals[key]["ready"], *key))
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("matrix", type=Path, help="matrix.json beside its case traces")
    args = parser.parse_args()
    try:
        rows = report(args.matrix)
    except (OSError, ValueError) as exc:
        parser.exit(1, f"{exc}\n")
    print(
        "Ready loops count intervals with a funded idle producer. Credit loops count each span once."
    )
    print(
        "Each ability lists ready loops covered by one receipt credit. Ability totals can overlap."
    )
    print(
        "Race\tCap\tReady loops\tCapped loops\tReady cases\tReady spans\tCredit loops\tAbility (loops)"
    )
    for row in rows:
        ability_counts = ", ".join(
            f"{ability} ({loops})" for ability, loops in row["abilities"]
        )
        print(
            row["race"],
            row["cap"],
            row["ready"],
            row["capped"],
            row["ready_cases"],
            row["ready_spans"],
            row["credit_ready"],
            ability_counts or "-",
            sep="\t",
        )


if __name__ == "__main__":
    main()
