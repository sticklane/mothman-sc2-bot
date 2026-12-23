"""Compare a delayed departure with its matched baseline in a fixed-clock drill."""

import argparse
import json
from collections import Counter
from pathlib import Path

from assault_study import frames, nearby, replay, score
from cohesion_review import ARMY_SOURCE, MATCH_KEYS, POLICY_KEYS, first_change


def launch(samples):
    for sample in samples:
        tags = {
            tag
            for cmd in sample["commands"]
            if cmd["source"] == ARMY_SOURCE
            and cmd["ability"] == 23
            and cmd.get("point")
            and cmd["code"] == 1
            for tag in cmd["tags"]
        }
        if tags:
            kinds = {u[0]: u[2] for u in sample["units"] if not u[1]}
            return {"tick": sample["tick"], "kinds": Counter(kinds[t] for t in tags)}
    return None


def trade(rows, side):
    ours, theirs = (score(rows, i) for i in (side, 3 - side))
    return {
        "ours": ours,
        "enemy": theirs,
        "known_net": theirs["known_value"] - ours["known_value"],
    }


def arm(match, samples, radius, window):
    game = replay(match)
    side = match["player_id"]
    setup = match["siege"]
    # Anchor both sides to the same injected defense. Count all casualties
    # at the fixed endpoint as well, including those outside this encounter.
    wave = min(
        (w for w in setup["waves"] if not w["ally"] and not w.get("home")),
        key=lambda w: w["tick"],
    )
    center = [a + wave[d] for a, d in zip(setup["anchor"], ("dx", "dy"), strict=True)]
    end = match["end_tick"]
    rows = nearby(game["kills"], center, radius, wave["tick"] - 1, end)
    first = min((r[0] for r in rows), default=None)
    full = first is not None and first + window <= end
    local = trade([r for r in rows if r[0] <= first + window], side) if full else None
    result = {
        "departure": launch(samples),
        "first_local_death": first,
        "local": local,
        "total": trade(game["kills"], side),
        "expansion": match["stats"]["expansion_complete"],
    }

    raids = [w["tick"] for w in setup["waves"] if w.get("home") and not w["ally"]]
    if raids:
        start = min(raids)
        if not 0 < start < end:
            raise ValueError("incomplete home raid")
        result["home"] = trade(
            nearby(game["kills"], setup["home"], radius, start - 1, end), side
        )
        result["home"]["start"] = start
        # Economy is the whole player. The natural can mask a devastated main.
        result["economy"] = {
            "minerals_collected": match["score"]["collected_minerals"],
            "gas_collected": match["score"]["collected_vespene"],
            "workers": next(
                (c["workers"] for c in match["checkpoints"] if c["tick"] == end), None
            ),
        }
    return result


def compare(base, trial, *, radius=18, window=896):
    left, right = (dict(m["siege"]) for m in (base, trial))

    # Development captures stored this setting on the scenario.
    def enabled(m, setup):
        flag = setup.pop("wait_for_support", False)
        if flag and "wait_for_support" in m:
            raise ValueError("ambiguous departure setting")
        return m.get("wait_for_support", flag)

    if (
        not 0 < radius < float("inf")
        or window <= 0
        or enabled(base, left) is not False
        or enabled(trial, right) is not True
        or left != right
        or base["end_tick"] != trial["end_tick"]
        or left.get("at_opponent") is not True
        or not any(not w["ally"] and not w.get("home") for w in left["waves"])
        or base["study"]["start"] != trial["study"]["start"]
        or any(base[k] != trial[k] for k in MATCH_KEYS)
        or any(
            base.get(k) != trial.get(k)
            for k in (*POLICY_KEYS, "cohesion", "twelve_pool", "opponent_requested")
        )
        or ("support_tech" in base) != ("support_tech" in trial)
    ):
        raise ValueError(
            "expected matched attack drills with only the departure policy changed"
        )
    old, new = frames(base), frames(trial)
    change = first_change(old, new, base["study"]["start"])
    a, b = arm(base, old, radius, window), arm(trial, new, radius, window)
    if change["tick"] is not None and (
        a["departure"] is None
        or change["tick"] != a["departure"]["tick"]
        or b["departure"] is not None
        and b["departure"]["tick"] <= change["tick"]
    ):
        raise ValueError("intervention was not a deferred first departure")

    def delta(key):
        if not a[key] or not b[key]:
            return None
        return b[key]["known_net"] - a[key]["known_net"]

    result = {
        "first_change": change,
        "radius": radius,
        "window": window,
        "baseline": a,
        "trial": b,
        "local_delta": delta("local"),
        "total_delta": delta("total"),
    }

    if "home" in a:
        result["home_delta"] = delta("home")
        result["extra_workers_lost_at_home"] = (
            b["home"]["ours"]["worker_losses"] - a["home"]["ours"]["worker_losses"]
        )
        result["minerals_collected_delta"] = (
            b["economy"]["minerals_collected"] - a["economy"]["minerals_collected"]
        )
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("trial", type=Path)
    parser.add_argument("--radius", type=float, default=18)
    parser.add_argument("--window", type=int, default=896)
    args = parser.parse_args()
    print(
        json.dumps(
            compare(
                json.loads(args.baseline.read_text()),
                json.loads(args.trial.read_text()),
                radius=args.radius,
                window=args.window,
            ),
            indent=2,
        )
    )
