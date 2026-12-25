"""Score the first fallback decision against measured alternatives."""

import argparse
import hashlib
import json
from collections import Counter, defaultdict
from pathlib import Path

from branch_drill import STEP
from motion_advisor import predict
from motion_opening import observations
from native_opening import sha256
from rally_drill import END, LINE, MEET, POLICIES, QUIET, joined
from target_context import catalog
from volley_choice import measure


def prior(commands, tick):
    """The observation precedes commands issued on its tick."""
    orders = {}
    for absolute, batch in commands:
        at = absolute - 2 * STEP
        if not tick - 90 <= at < tick:
            continue
        for command in batch:
            if command["ability"] == 16:
                order = ("move", (command["x"], command["y"]))
            elif command["ability"] in (23, 3674):
                order = (
                    ("target", None)
                    if command["target"]
                    else ("attack", (command["x"], command["y"]))
                )
            else:
                raise ValueError("unexpected drill command")
            orders.update(dict.fromkeys(command["units"], order))
    return orders


def inputs(mu, trial, tick, names, *, with_support=False):
    frame = trial["frames"][str(tick)]
    kinds = trial["kinds"]

    def unit(tag):
        return names[kinds[str(tag)]], frame[str(tag)][2:4]

    # Include the reserve in local counts, but only defenders vote.
    allies = [
        (k, *unit(k)) for k in trial["line"] + trial["reserve"] if str(k) in frame
    ]
    foes = [unit(k) for k in trial["foes"] if str(k) in frame]
    history = None
    if with_support:
        old = trial["frames"][str(max(0, tick - 240))]
        history = {k: old[str(k)][2:4] for k, _, _ in allies if str(k) in old and tick}
    rows = observations(
        mu,
        trial["spawns"],
        allies,
        foes,
        previous=prior(trial["commands"], tick),
        ally_history=history,
    )
    return [row for row, a in zip(rows, allies, strict=True) if a[0] in trial["line"]]


def decision(rows, lane, direction):
    if not rows:
        return "hold", []
    guesses = [
        (order, d)
        for (order, _), (d,) in zip(
            predict(lane, rows), predict(direction, rows), strict=True
        )
    ]
    move = 2 * guesses.count(("move", "back")) > len(guesses)
    return ("volley" if move else "hold"), guesses


def quick_replacement(r):
    """Did at least one original defender receive a direct attack within two steps?"""
    if r["retake"] is None:
        return False
    start = r["retake"] + 2 * STEP
    return any(
        c["target"] and set(r["line"]).intersection(c["units"])
        for at, batch in r["commands"]
        if start < at <= start + 2 * STEP
        for c in batch
        if c["ability"] in (23, 3674)
    )


def outcome(r):
    frames = {
        int(t): {int(k): v for k, v in frame.items()}
        for t, frame in r["frames"].items()
    }
    if set(frames) != set(range(0, END + STEP, STEP)):
        raise ValueError("missing checkpoint")
    deaths = {int(k): v for k, v in r["deaths"].items()}
    us = r["line"] + r["reserve"]
    obj = r["objective"]
    end = measure(frames, deaths, us, r["foes"], None)
    if end["taken"] is None or any(
        v != r["checks"][str(END)][k] for k, v in end.items()
    ):
        raise ValueError("inconsistent combat outcome")
    hp = 0 if obj in deaths else frames[END][obj][0]
    missing = sum(k not in deaths and k not in frames[END] for k in r["foes"])
    return Counter(
        starts=1,
        retakes=int(r["retake"] is not None),
        quick_replacements=int(quick_replacement(r)),
        line_present=int(
            any(
                k in frames[END] and frames[END][k][2] >= LINE[0] - 1 for k in r["line"]
            )
        ),
        kills=end["kills"],
        units=len(us),
        lost=end["lost"],
        cleared=int(end["kills"] == len(r["foes"]) and end["lost"] < len(us)),
        wipes=int(end["lost"] == len(us)),
        unobserved=missing,
        building_lost=int(obj in deaths),
        building_damage=frames[0][obj][0] - hp,
        commands=sum(len(b) for _, b in r["commands"]),
    )


def before(trial, tick):
    return [(t, b) for t, b in trial["commands"] if t < tick + 2 * STEP]


def ready(r, tick, frame, live, rule):
    if rule == "joined":
        return joined(live, set(r["reserve"]).intersection(frame), frame)
    if rule != "quiet":
        raise ValueError("unknown return rule")
    return tick >= QUIET and not any(
        str(k) in r["frames"][str(t)]
        for t in range(tick - QUIET + STEP, tick + STEP, STEP)
        for k in r["foes"]
    )


def validate(trials, delay, rule="joined"):
    if set(trials) != set(POLICIES):
        raise ValueError("incomplete arms")
    for arm, r in trials.items():
        advance = arm == "retake"
        base = trials["volley" if advance else "hold"]
        if advance:
            if r["trigger"] != base["trigger"]:
                raise ValueError("different fallback trigger")
        elif r["retake"] is not None:
            raise ValueError("unexpected retake")
        tick = r["retake" if advance else "trigger"]
        if tick is None:
            if r != base:
                raise ValueError("untriggered policy diverged")
            continue
        if (
            tick not in range(0, END, STEP)
            or arm == "hold"
            or any(
                base[k] != r[k]
                for k in (
                    "prefix",
                    "spawns",
                    "kinds",
                    "line",
                    "reserve",
                    "foes",
                    "objective",
                )
            )
        ):
            raise ValueError("different starts or invalid intervention")
        if any(
            base["frames"][str(t)] != r["frames"][str(t)]
            for t in range(0, tick + STEP, STEP)
        ):
            raise ValueError("observations differ before intervention")
        if before(base, tick) != before(r, tick):
            raise ValueError("different earlier commands")
        frame = {int(k): v for k, v in r["frames"][str(tick)].items()}
        live = set(r["line"]).intersection(frame)
        if advance and (
            r["trigger"] is None
            or tick <= max(delay, r["trigger"])
            or not ready(r, tick, frame, live, rule)
        ):
            raise ValueError("early return")
        ability, point = (23, LINE) if advance else (16, MEET)
        if not live or not any(
            c["ability"] == ability
            and not c["queued"]
            and set(c["units"]) == live
            and not c["target"]
            and (c["x"], c["y"]) == point
            for t, b in r["commands"]
            if t == tick + 2 * STEP
            for c in b
        ):
            raise ValueError("missing scheduled order")


def compare(reports, names, lane, direction):
    if (
        not lane.get("contact")
        or not lane.get("spawn_only")
        or not direction.get("contact")
        or not direction.get("spawn_only")
    ):
        raise ValueError("expected contact and lane models")
    if set(lane["train_games"]) != set(direction["train_games"]):
        raise ValueError("different training splits")
    fields = lane.get("support") or direction.get("support")
    totals = defaultdict(lambda: defaultdict(Counter))
    seen = set()
    details = []
    distinct = defaultdict(set)
    settings = None
    for report in reports:
        case = report["case"]
        now = {
            k: report[k]
            for k in ("build", "map_sha256", "dispatcher_sha256", "data_sha256")
        }
        now.update(
            caps=case["caps"],
            reveal=case["reveal"],
            return_after=case.get("return_after", "joined"),
        )
        if settings is not None and settings != now:
            raise ValueError(
                "different builds, visibility, return rules or command limits"
            )
        settings = now
        trials = report["trials"]
        validate(trials, case["delay"], now["return_after"])
        base = trials["hold"]
        key = base["prefix"], case["delay"]
        if key in seen:
            raise ValueError("duplicate drill")
        seen.add(key)
        mu = case["matchup"]
        tick = trials["volley"]["trigger"]
        rows = (
            inputs(mu, base, tick, names, with_support=bool(fields))
            if tick is not None
            else []
        )
        # Equal inputs cannot yield different advice, even after retraining.
        digest = (
            hashlib.sha256(json.dumps(sorted(rows, key=repr)).encode()).hexdigest()
            if rows
            else None
        )
        selected, votes = decision(rows, lane, direction)
        results = {k: outcome(v) for k, v in trials.items()}
        for group in (mu, "all"):
            if digest:
                distinct[group].add(digest)
            for arm, stats in results.items():
                totals[group][arm].update(stats)
            totals[group]["model"].update(results[selected])
            totals[group]["model_retake"].update(
                results["retake" if selected == "volley" else "hold"]
            )
            totals[group]["choices"][selected] += 1
        details.append(
            {
                "case": case,
                "tick": tick,
                "inputs_sha256": digest,
                "votes": votes,
                "selected": selected,
                "results": results,
            }
        )
    return {
        "settings": settings,
        "totals": totals,
        "distinct_inputs": {k: len(v) for k, v in distinct.items()},
        "details": details,
    }


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    for key in ("data", "lane", "direction"):
        p.add_argument(key, type=Path)
    p.add_argument("reports", nargs="+", type=Path)
    args = p.parse_args()
    reports = [json.loads(path.read_bytes()) for path in args.reports]
    if reports[0]["data_sha256"] != sha256(args.data):
        p.error("wrong unit data")
    names, _ = catalog(args.data)
    result = compare(
        reports,
        names,
        json.loads(args.lane.read_bytes()),
        json.loads(args.direction.read_bytes()),
    )
    result.update(
        lane_sha256=sha256(args.lane), direction_sha256=sha256(args.direction)
    )
    print(json.dumps(result, indent=2))
