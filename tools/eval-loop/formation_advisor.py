"""Compare a frozen motion model with the source of a mined fight and both drill arms.

Use the pro map for spatial context. Translate actual drill spawn offsets back
to the replay anchor. Never assume SC2 spawned identical units in tag order.
"""

import argparse
import hashlib
import json
from collections import Counter, defaultdict
from math import dist
from pathlib import Path

from choice_contacts import decode, sampled_form
from clips import _streams
from duel_advisor import history
from interactions import form
from map_orders import contact, landmarks, motion, normalize_unit, records, zone
from mine_formations import ALL_UNIT_IDS, CONTACT_RADIUS
from motion_advisor import grouped_metrics, infer, metrics
from pair_events import extract
from pair_events import tag as event_tag
from study_formations import identity, net_trade, sha, summarize_trial, write_json

NAMES = {kind: normalize_unit(name) for name, kind in ALL_UNIT_IDS.items()}


def roster(data, fixture):
    tick, side = fixture["tick"], fixture["side"]
    frame = {tag: (x, y) for t, tag, x, y in data["positions"] if t == tick}
    candidates = [tag for tag in frame if tag >> 18 == fixture["contact"]["anchor"]]
    (anchor,) = candidates
    x, y = frame[anchor]
    rows = {}
    for tag, (cx, cy) in frame.items():
        unit = data["units"][tag]
        kind = ALL_UNIT_IDS.get(sampled_form(data, unit, tag, tick))
        if unit[0] in (1, 2) and kind and dist((x, y), (cx, cy)) <= CONTACT_RADIUS:
            rows[tag] = (1 if unit[0] == side else 2, kind, cx - x, cy - y)
    if rows[anchor][0] != 1 or Counter(rows.values()) != Counter(
        map(tuple, fixture["units"])
    ):
        raise ValueError("source snapshot does not match fixture")
    return (x, y), {tag for tag, row in rows.items() if row[0] == 1}


def command_window(fixture, data, commands, tracker, actors, end):
    """Separate selection events from unit labels. Only explicit deaths count."""
    tick = fixture["tick"]
    positions = {k: (x, y) for t, k, x, y in data["positions"] if t == tick}
    foes = defaultdict(list)
    for k, xy in positions.items():
        unit = data["units"][k]
        name = sampled_form(data, unit, k, tick)
        if unit[0] == 3 - fixture["side"] and name in ALL_UNIT_IDS:
            foes[name].append(xy)
    deaths = {
        event_tag(e): e["_gameloop"] - tick
        for e in tracker
        if e["_event"].endswith(".SUnitDiedEvent")
        and tick < e["_gameloop"] <= tick + 240
        and event_tag(e) in actors
    }
    events = []
    for at, owner, selected, kind, target, point in commands:
        local = actors.intersection(selected)
        if (
            not local
            or owner != fixture["side"]
            or abs(at - tick) > 90
            or kind == "other"
        ):
            continue
        # Compare the destination to fixed snapshot positions, never to future positions.
        separation = {}
        if point:
            for name, points in foes.items():
                near = {k: min(dist(positions[k], p) for p in points) for k in local}
                if min(near.values()) <= 12:
                    separation[name] = {
                        "before": near,
                        "destination": min(dist(point, p) for p in points),
                    }
        events.append(
            {
                "offset": at - tick,
                "kind": kind,
                "selected": len(selected),
                "local": sorted(local),
                "separation": separation,
                "target_type": form(data["units"][target], at)
                if target in data["units"]
                else None,
            }
        )
    return {
        "key": fixture["key"],
        "tick": tick,
        "anchor": fixture["contact"]["anchor"],
        "actors": sorted(actors),
        "observed_loops": min(240, end - tick),
        "death_offsets": deaths,
        "commands": events,
    }


def decode_game(path):
    with _streams(path) as (archive, header, proto):
        build = header["m_version"]["m_baseBuild"]
        tracker = list(
            proto.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            )
        )
        commands = decode(
            tracker,
            proto.decode_replay_game_events(archive.read_file("replay.game.events")),
            build,
        )
        if commands is None:
            raise ValueError(f"unmapped pro commands for build {build}")
        data = extract(tracker, ())
    return header, tracker, commands, data


def source(path, fixture, contact_model, *, spawn_only=False):
    digest = sha(path)
    if fixture["key"] != "pro" + digest:
        raise ValueError("replay hash mismatch")
    header, tracker, commands, data = decode_game(path)
    build = header["m_version"]["m_baseBuild"]
    anchor, tags = roster(data, fixture)
    side, tick = fixture["side"], fixture["tick"]
    mu = fixture.get("matchup", "TvT")
    samples = []
    for row, movement in records(
        data,
        commands,
        side,
        header["m_elapsedGameLoops"],
        mu,
        with_motion=True,
        spawn_only=spawn_only,
    ):
        _, name, _, t, _, tag, _, previous, goal, nearby, y = row
        if t == tick and tag in tags:
            context = (
                mu,
                name,
                previous,
                goal,
                nearby,
                *(y["contact"] if contact_model else ()),
                y["location"],
            )
            samples.append(
                (
                    tag,
                    (
                        "pro",
                        digest,
                        context,
                        movement,
                        y.get("order"),
                        y.get("arrival"),
                    ),
                )
            )
    if {tag for tag, _ in samples} != tags:
        raise ValueError("incomplete pro window")
    window = command_window(
        fixture, data, commands, tracker, tags, header["m_elapsedGameLoops"]
    )
    return (
        samples,
        anchor,
        landmarks(data["units"], spawn_only=spawn_only),
        build,
        window,
    )


def without_history(row):
    """Keep the pro snapshot and labels, hide order and movement history as at spawn."""
    split, digest, context, movement, order, arrival = row
    matchup, name, _, _, *local = context
    x, y, _, _, _, _, _, _, scale = movement
    return (
        split,
        digest,
        (matchup, name, "unknown", None, *local),
        (x, y, False, 0, 0, False, 0, 0, scale),
        order,
        arrival,
    )


def drill(front, fixture, anchor, sites, contact_model):
    side, tick = fixture["side"], fixture["tick"]
    guards, attackers = front["guards"], front["attackers"]
    tags = guards + attackers
    names = {
        tag: NAMES[unit[0]] for tag, unit in zip(tags, front["initial"], strict=True)
    }
    roster_counts = Counter(
        (1 if tag in guards else 2, name) for tag, name in names.items()
    )
    if len(names) != len(tags) or roster_counts != Counter(
        (s, NAMES[k]) for s, k, *_ in fixture["units"]
    ):
        raise ValueError("drill roster mismatch")
    start, allies, enemies = front["samples"][0]
    if front["samples"][-1][0] < start + 90 or any(
        order[0] < start for order in front["orders"]
    ):
        raise ValueError("incomplete order window")
    if {u[0] for u in allies} != set(guards) or {u[0] for u in enemies} != set(
        attackers
    ):
        raise ValueError("partial first observation")
    cx, cy = front["center"]

    def translate(units):
        return {
            tag: (x - cx + anchor[0], y - cy + anchor[1]) for tag, x, y, *_ in units
        }

    friends = translate(allies)
    foes = [(names[tag], xy) for tag, xy in translate(enemies).items()]
    log = [
        (at, ability, 1, actors, target)
        for at, ability, actors, target, _ in front["orders"]
        if start <= at < start + 90
    ]
    orders = history(log, lambda _: attackers)
    future = next(
        (translate(us) for t, us, _ in front["samples"] if t == start + 240), {}
    )
    for tag, point in friends.items():
        local = contact(point, tag, friends.items(), foes)
        context = (
            fixture.get("matchup", "TvT"),
            names[tag],
            "unknown",
            None,
            local[0] is not None,
            *(local if contact_model else ()),
            zone(point, side, tick, sites),
        )
        actual = orders[tag][0][1] if orders[tag] else None
        arrival = zone(future[tag], side, tick, sites) if tag in future else None
        yield (
            tag,
            (
                "drill",
                fixture["key"][3:],
                context,
                motion(point, None, None, side, sites),
                actual,
                arrival,
            ),
        )


def trials(paths, failures):
    for fixture, trial, config, delta in verified_trials(paths, failures):
        yield fixture, trial, config["alternative"], delta


def verified_trials(paths, failures):
    seen = set()
    for path in paths:
        study = json.loads(path.read_bytes())
        config = study["config"]
        for entry in study["trials"]:
            if "error" in entry:
                failures.append(
                    {
                        "study": str(path),
                        "sources": entry.get("sources", []),
                        "error": entry["error"],
                    }
                )
                continue
            fixture = entry["fixture"]
            key = identity(fixture)
            if key in seen:
                raise ValueError("duplicate formation")
            seen.add(key)
            batch = json.loads(Path(entry["raw_batch"]).read_bytes())["response"]
            if batch["binary_sha256"] != config["binary_sha256"]:
                raise ValueError("wrong drill binary")
            (trial,) = (r for r in batch["trials"] if r["fixture"] == fixture)
            if summarize_trial(trial, key, config)["comparison"] != entry["comparison"]:
                raise ValueError("changed trial history")
            yield (
                fixture,
                trial,
                config,
                entry["comparison"]["paired_deltas"][0],
            )


def majority_result(forecasts, delta, order):
    """Choose one measured arm per trial from pre-command predictions only."""
    votes = forecasts.count(order)
    picked = 2 * votes > len(forecasts)
    trade = net_trade(delta["score"], include_friendly_fire=True)
    if trade is None or not forecasts:
        raise ValueError("missing paired score or predictions")
    return {
        "votes": votes,
        "units": len(forecasts),
        "picked": picked,
        "alternative_trade": trade,
        "alternative_deaths": delta["totals"]["guard_deaths"],
    }


def attack_move_result(forecasts, delta):
    return majority_result(forecasts, delta, "attack")


def withdrawal_metadata(fixture, trial, config):
    arm = config["alternative"]
    base = trial["defend"]["fronts"]
    for left, right in zip(base, trial[arm]["fronts"], strict=True):
        if (
            any(
                left[k] != right[k]
                for k in ("center", "initial", "guards", "attackers")
            )
            or left["samples"][0] != right["samples"][0]
        ):
            raise ValueError("changed spawn")
    return {
        "matchup": fixture.get("matchup", "TvT"),
        "fronts": len(base),
        "omission_delta": omitted(trial, arm) - omitted(trial, "defend"),
        "fixture_hash": hashlib.sha256(identity(fixture).encode()).hexdigest(),
        "settings": {k: v for k, v in config.items() if k != "fronts"},
    }


def order_timing(trial, arm):
    """Compare issued orders for the same guard on the same front."""

    def first(front):
        times = {}
        for at, _, actors, *_ in front["orders"]:
            for tag in actors:
                times[tag] = min(at, times.get(tag, at))
        return times

    timing = Counter()
    for a, b in zip(trial["defend"]["fronts"], trial[arm]["fronts"], strict=True):
        ltimes, rtimes = first(a), first(b)
        for tag in a["guards"]:
            left, right = ltimes.get(tag), rtimes.get(tag)
            if left == right:
                timing["neither" if left is None else "same"] += 1
            elif left is None:
                timing["new"] += 1
            elif right is None:
                timing["missing"] += 1
            else:
                timing["later" if right > left else "earlier"] += 1
                timing["net_delay_loops"] += right - left
    return dict(timing)


def volley_trial(fixture, trial, config, delta):
    arm = config["alternative"]
    meta = withdrawal_metadata(fixture, trial, config)
    trade = net_trade(delta["score"], include_friendly_fire=True)
    if trade is None:
        raise ValueError("missing paired volley trade")
    return {
        **meta,
        "key": fixture["key"],
        "tick": fixture["tick"],
        "alternative_trade": trade,
        "alternative_deaths": delta["totals"]["guard_deaths"],
        "first_order": order_timing(trial, arm),
        "issued": {
            k: sum(len(f["orders"]) for f in trial[k]["fronts"])
            for k in ("defend", arm)
        },
    }


def withdrawal_report(choices, selector="majority_move"):
    """Compare with random selection at the same rate in each matchup and size."""
    strata = defaultdict(list)
    for row in choices:
        strata[row["matchup"], row["fronts"]].append(row)
    expected = sum(
        sum(c["picked"] for c in group)
        * sum(c["alternative_trade"] for c in group)
        / len(group)
        for group in strata.values()
    )
    picked = [c for c in choices if c["picked"]]
    return {
        "always": outcomes(choices),
        selector: outcomes(picked),
        "skipped": outcomes([c for c in choices if not c["picked"]]),
        "expected_random_trade": expected,
        "selected_trade_without_one_game": leave_one_game_out(choices),
        "extra_omitted_unit_orders": sum(c["omission_delta"] for c in picked),
        "trials": choices,
    }


def leave_one_game_out(choices):
    """Range of total changes after dropping each replay, including skipped games."""
    by_game = Counter()
    for c in choices:
        by_game[c["key"]] += c["alternative_trade"] if c["picked"] else 0
    if len(by_game) < 2:
        return None
    total = by_game.total()
    return [total - max(by_game.values()), total - min(by_game.values())]


def volley_totals(rows):
    timing, orders = Counter(), Counter()
    for row in rows:
        timing.update(row["first_order"])
        orders.update(row["issued"])
    return {
        **outcomes(rows),
        "first_order": dict(timing),
        "issued": dict(orders),
        "extra_omitted_unit_orders": sum(r["omission_delta"] for r in rows),
    }


def compare_fronts(single, parallel):
    """Keep the same model, formation, binary, seed, map and limits."""
    if single["weights"] != parallel["weights"]:
        raise ValueError("different model weights")

    volley = bool(parallel.get("ranged_volley", {}).get("trials"))
    key = "ranged_volley" if volley else "covered_withdrawal"

    def index(report, isolated):
        rows = report.get(key, {}).get("trials", [])
        if not rows or any((r["fronts"] == 1) != isolated for r in rows):
            raise ValueError(
                "expected isolated and simultaneous studies for the same policy"
            )
        found = {c["fixture_hash"]: c for c in rows}
        if len(found) != len(rows):
            raise ValueError("duplicate formation")
        return found

    left, right = index(single, True), index(parallel, False)
    common = sorted(left.keys() & right.keys())
    if not common:
        raise ValueError("no common formations")
    changed, reversals = [], []
    for k in common:
        a, b = left[k], right[k]
        if a["settings"] != b["settings"]:
            raise ValueError("different study settings")
        if not volley and a["picked"] != b["picked"]:
            changed.append(k)
        if a["alternative_trade"] * b["alternative_trade"] < 0:
            reversals.append(k)
    paired = {
        "paired": len(common),
        "single_only": sorted(left.keys() - right.keys()),
        "parallel_only": sorted(right.keys() - left.keys()),
        "trade_reversals": reversals,
    }
    if volley:
        return {
            **paired,
            "single": volley_totals([left[k] for k in common]),
            "parallel": volley_totals([right[k] for k in common]),
        }
    return {
        **paired,
        "changed_choices": changed,
        "picked_single": outcomes([left[k] for k in common if left[k]["picked"]]),
        "picked_parallel": outcomes([right[k] for k in common if right[k]["picked"]]),
    }


def omitted(trial, arm):
    return sum(
        len(admission["omissions"])
        for front in trial[arm]["fronts"]
        for admission in front["admissions"]
    )


def outcomes(choices):
    return {
        "trials": len(choices),
        "better": sum(c["alternative_trade"] > 0 for c in choices),
        "worse": sum(c["alternative_trade"] < 0 for c in choices),
        "tied": sum(c["alternative_trade"] == 0 for c in choices),
        "net_trade": sum(c["alternative_trade"] for c in choices),
        "defenders_saved": -sum(c["alternative_deaths"] for c in choices),
    }


def evaluate(weights, root, paths):
    model = json.loads(weights.read_bytes())
    use_contact = model.get("contact", False)
    files = {p.stem: p for p in root.rglob("*.SC2Replay")}
    groups = defaultdict(list)
    seen_builds = Counter()
    excluded = []
    decisions = []
    volleys = []
    failures = []
    windows = []
    for fixture, trial, config, delta in verified_trials(paths, failures):
        arm = config["alternative"]
        digest = fixture["key"][3:]
        if digest in model["train_games"]:
            excluded.append(digest)
            continue
        if "anchor" not in fixture.get("contact", {}):
            raise ValueError("expected a mined contact with a tracker anchor")
        pro, anchor, sites, build, window = source(
            files[digest],
            fixture,
            use_contact,
            spawn_only=model.get("spawn_only", False),
        )
        windows.append(window)
        seen_builds[build] += 1

        def add(group, index, samples, tick=fixture["tick"]):
            for tag, row in samples:
                groups[group].append((tick, index, tag, row))

        add("pro", None, pro)
        add("pro_no_history", None, ((tag, without_history(row)) for tag, row in pro))
        start = len(groups["defend"])
        for group in ("defend", arm):
            for index, front in enumerate(trial[group]["fronts"], 1):
                add(group, index, drill(front, fixture, anchor, sites, use_contact))
        if arm == "ranged-volley":
            volleys.append(volley_trial(fixture, trial, config, delta))
        if arm in ("idle-attack-move", "covered-withdrawal"):
            meta = {
                "key": fixture["key"],
                "tick": fixture["tick"],
                "anchor": fixture["contact"]["anchor"],
            }
            if arm == "covered-withdrawal":
                meta.update(withdrawal_metadata(fixture, trial, config))
            decisions.append((arm, meta, start, len(groups["defend"]), delta))
    choices = []
    withdrawal_choices = []
    summary = {}
    details = []
    for group, entries in groups.items():
        rows = [e[-1] for e in entries]
        predictions, probs = infer(model, rows)
        if group == "defend":
            for arm, meta, start, stop, delta in decisions:
                forecasts = [p[0] for p in predictions[start:stop]]
                if arm == "covered-withdrawal":
                    withdrawal_choices.append(
                        {**meta, **majority_result(forecasts, delta, "move")}
                    )
                else:
                    choices.append({**meta, **attack_move_result(forecasts, delta)})
        summary[group] = dict(
            metrics(rows, predictions, probs),
            units=len(rows),
            by_matchup=grouped_metrics(rows, predictions, probs, field=0),
            by_unit=grouped_metrics(rows, predictions, probs, field=1),
            observed=Counter(r[4] for r in rows if r[4]),
            forecast=Counter(p[0] for p in predictions),
        )
        for (tick, index, tag, r), p in zip(entries, predictions, strict=True):
            details.append(
                {
                    "source": r[1],
                    "tick": tick,
                    "policy": group,
                    "front": index,
                    "tag": tag,
                    "matchup": r[2][0],
                    "unit": r[2][1],
                    "zone": r[2][-1],
                    "previous": r[2][2],
                    "order": r[4],
                    "prediction": p[0],
                    "arrival": r[5],
                    "predicted_arrival": p[1],
                }
            )
    return {
        "weights": sha(weights),
        "studies": [sha(p) for p in paths],
        "builds": seen_builds,
        "excluded_training": excluded,
        "unpaired": failures,
        "always_attack_move": outcomes(choices),
        "majority_attack_move": outcomes([c for c in choices if c["picked"]]),
        "summary": summary,
        "samples": details,
        "pro_windows": windows,
        "attack_move_trials": choices,
        "covered_withdrawal": withdrawal_report(withdrawal_choices),
        "ranged_volley": {"outcomes": volley_totals(volleys), "trials": volleys},
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("weights", type=Path)
    parser.add_argument("replays", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("studies", type=Path, nargs="+")
    parser.add_argument(
        "--single-front",
        type=Path,
        help="previous formation advisor report for the same withdrawal or volley trials on one front",
    )
    args = parser.parse_args()
    result = evaluate(args.weights, args.replays, args.studies)
    if args.single_front:
        result["front_comparison"] = compare_fronts(
            json.loads(args.single_front.read_bytes()), result
        )
    write_json(args.out, result)
    if result["covered_withdrawal"]["trials"]:
        print(
            json.dumps(
                {k: v for k, v in result["covered_withdrawal"].items() if k != "trials"}
            )
        )
    print(
        json.dumps(
            {
                k: result[k]
                for k in (
                    "builds",
                    "unpaired",
                    "always_attack_move",
                    "majority_attack_move",
                )
            }
            | {
                "summary": {
                    arm: {k: v for k, v in scores.items() if not k.startswith("by_")}
                    for arm, scores in result["summary"].items()
                },
                "ranged_volley": result["ranged_volley"]["outcomes"],
            }
        )
    )
