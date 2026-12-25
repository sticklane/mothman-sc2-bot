"""Trace the first change to individual orders in paired native formation drills."""

import argparse
import hashlib
import json
from collections import Counter, defaultdict
from pathlib import Path

from engagement_comparison import first_order_change
from formation_advisor import leave_one_game_out, omitted, verified_trials
from study_formations import identity, net_trade, sha, write_json


def orders_by_actor(orders):
    result = defaultdict(list)
    for _, ability, tags, target, queued in orders:
        for tag in tags:
            result[tag].append([ability, target, queued])
    return result


def observe(front, actors, start, end):
    """Only count adjacent observations. Missing units are not confirmed losses."""
    death = {int(k): t for k, t in front["death_ticks"].items()}
    samples = [
        {k: (hp, cd) for k, _, _, hp, cd, _ in us if k in actors}
        for t, us, _ in front["samples"]
        if start <= t <= end
    ]
    if len(samples) != 1 + (end - start) // 4 or set(samples[0]) != actors:
        return None
    shots = 0
    for i, current in enumerate(samples[1:], 1):
        at = start + i * 4
        for k in actors:
            if death.get(k, end + 1) <= at:
                continue
            if k not in current:
                return None
            shots += current[k][1] > samples[i - 1][k][1]
    alive = [k for k in actors if death.get(k, end + 1) > end]
    return {
        "cooldown_rises": shots,
        "deaths": len(actors) - len(alive),
        "hp_change": sum(samples[-1][k][0] for k in alive)
        - sum(v[0] for v in samples[0].values()),
    }


def exchange(before, after, loops):
    # A different order at one site can consume another site's command budget.
    # Stop the common history at the first changed command anywhere.
    pairs = list(zip(before, after, strict=True))
    changes = [first_order_change(a, b) for a, b in pairs]
    first = min((c["tick"] for c in changes if c), default=None)
    if first is None:
        return None
    sites = []
    for index, ((a, b), change) in enumerate(zip(pairs, changes, strict=True), 1):
        if not change or change["tick"] != first:
            continue
        left, right = (orders_by_actor(change[k]) for k in ("defend", "policy"))
        actors = {k for k in left.keys() | right.keys() if left[k] != right[k]}
        sites.append(
            {
                "site": index,
                "actors": [
                    {"tag": k, "before": left[k], "after": right[k]}
                    for k in sorted(actors)
                ],
                "defend": observe(a, actors, first, first + loops),
                "policy": observe(b, actors, first, first + loops),
            }
        )
    return {"tick": first, "sites": sites}


def by_source(trials):
    """Do not count several windows or orientations from one replay as independent games."""
    grouped = defaultdict(list)
    for row in trials:
        grouped[row["key"]].append(row["trade"])
    return {
        key: {
            "pairs": len(trades),
            "mean": sum(trades) / len(trades),
            "minimum": min(trades),
            "maximum": max(trades),
        }
        for key, trades in grouped.items()
    }


def analyze(study, loops):
    if loops <= 0 or loops % 4:
        raise ValueError("window must contain complete four-loop intervals")
    failures = []
    trials = []
    totals = Counter()
    for fixture, trial, cfg, d in verified_trials([study], failures):
        arm = cfg["alternative"]
        first = exchange(trial["defend"]["fronts"], trial[arm]["fronts"], loops)
        trade = net_trade(d["score"], include_friendly_fire=True)
        if trade is None:
            raise ValueError("missing trade")
        totals["trade"] += trade
        totals["extra_omissions"] += omitted(trial, arm) - omitted(trial, "defend")
        if first:
            totals["changed_trials"] += 1
            for site in first["sites"]:
                if not site["actors"]:
                    totals["group_or_order_only_sites"] += 1
                elif site["defend"] is None or site["policy"] is None:
                    totals["incomplete_sites"] += 1
                else:
                    totals["complete_sites"] += 1
                    totals["actors"] += len(site["actors"])
                    for key, value in site["policy"].items():
                        totals["extra_" + key] += value - site["defend"][key]
        trials.append(
            {
                "key": fixture["key"],
                "fixture_sha256": hashlib.sha256(
                    identity(fixture).encode()
                ).hexdigest(),
                "tick": fixture["tick"],
                "side": fixture["side"],
                "anchor": fixture.get("contact", {}).get("anchor"),
                "first": first,
                "trade": trade,
            }
        )
    sources = by_source(trials)
    sensitivity = leave_one_game_out(
        [
            {"key": r["key"], "alternative_trade": r["trade"], "picked": True}
            for r in trials
        ]
    )
    return {
        "study": sha(study),
        "window_loops": loops,
        "unpaired": failures,
        "trials": trials,
        "sources": sources,
        "summary": dict(
            totals,
            paired=len(trials),
            games=len(sources),
            mixed_sign_games=sum(
                v["minimum"] < 0 < v["maximum"] for v in sources.values()
            ),
            trade_without_one_game=sensitivity,
        ),
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("study", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--loops", type=int, default=24)
    args = parser.parse_args()
    result = analyze(args.study, args.loops)
    write_json(args.out, result)
    print(json.dumps(result["summary"]))
