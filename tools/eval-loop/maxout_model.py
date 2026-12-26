"""Offline, fixed-clock macro forecasting from the local pro replay split.

The input is JSONL with one mechanics export record per replay side. Every
decision uses tracker facts and confirmed mechanics through its own loop.
Labels use the next nonoverlapping 30 seconds, with absent or unobservable
outcomes masked. The fitted head predicts behavior, not the value of a
counterfactual order.
"""

import argparse
import json
from bisect import bisect_right
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from functools import partial
from itertools import takewhile
from pathlib import Path

from clips import hallucinated
from maxout_advice import review
from maxout_mechanics import STARTING_HALLS, _tracker_data
from maxout_production import tracker as production_tracker
from maxout_production import window as production_window
from maxout_roster import canonical, category, rosters
from native_opening import sha256
from pair_events import tag
from play_review import FPS, clean
from production_facilities import ZERG_LARVA_CONSUMED

STEP = 672
THROUGH = 10 * STEP
MECHANICS = {
    "P": ("chrono",),
    "T": ("mule", "scan"),
    "Z": ("inject", "tumor", "tumor_spread"),
}
ATTEMPTS = {"chrono", "scan"}


def action_name(mechanic):
    return mechanic + "_attempt" if mechanic in ATTEMPTS else mechanic


ACTIONS = ("worker_gap", "expansion", "production_gap") + tuple(
    action_name(mechanic) for moves in MECHANICS.values() for mechanic in moves
)
MECHANIC_ACTIONS = frozenset(
    action_name(name) for moves in MECHANICS.values() for name in moves
)
ARMY_PRODUCERS = {
    "Barracks",
    "Factory",
    "Starport",
    "Gateway",
    "WarpGate",
    "RoboticsFacility",
    "Stargate",
    "Hatchery",
    "Lair",
    "Hive",
}
WORKER_PRODUCERS = {
    "CommandCenter",
    "OrbitalCommand",
    "PlanetaryFortress",
    "Nexus",
    "Hatchery",
    "Lair",
    "Hive",
}
NON_ARMY = {"Overlord", "OverlordTransport", "Overseer"}
DAMAGE_GROUPS = ("workers", "bases", "units")
MIN_EXPANSION_GAMES = 5
MIN_PREFIX_EXPANSIONS = 3
BANK_FIELDS = {
    "minerals": ("m_scoreValueMineralsCurrent", 1),
    "gas": ("m_scoreValueVespeneCurrent", 1),
    "used": ("m_scoreValueFoodUsed", 4096),
    "cap": ("m_scoreValueFoodMade", 4096),
}


def tracker_windows(events, through):
    """Index replay deliveries, begun expansions, and observed bank samples."""
    facts = {side: defaultdict(list) for side in (1, 2)}
    entities = {}
    for event in events:
        tick = event["_gameloop"]
        if tick > through:
            break
        kind = event["_event"].rsplit(".", 1)[-1]
        if kind == "SPlayerStatsEvent":
            side = event["m_playerId"]
            if side in facts:
                bank = event["m_stats"]
                values = {
                    name: bank[key] / scale
                    for name, (key, scale) in BANK_FIELDS.items()
                    if key in bank
                }
                facts[side]["bank"].append((tick, values))
            continue
        unit = tag(event)
        if unit is None:
            continue
        if kind in {"SUnitBornEvent", "SUnitInitEvent"}:
            name = canonical(clean(event["m_unitTypeName"]))
            side = event["m_controlPlayerId"]
            complete = kind == "SUnitBornEvent"
            illusion = hallucinated(event)
            entities[unit] = (side, name, complete, illusion)
            if side not in facts or illusion or not tick:
                continue
            group = category(name)
            if group == "production" or name == "SpawningPool":
                facts[side]["production_started"].append(tick)
            if group == "bases" and (
                not complete or name in {"CommandCenter", "Nexus", "Hatchery"}
            ):
                facts[side]["expansion"].append(tick)
            if complete:
                delivery(facts[side], tick, group, name)
        elif unit in entities:
            side, name, complete, illusion = entities[unit]
            if kind == "SUnitDiedEvent":
                if (
                    not illusion
                    and side in facts
                    and event.get("m_killerPlayerId") == 3 - side
                ):
                    group = category(name)
                    if (
                        group in DAMAGE_GROUPS
                        and (complete or group == "bases")
                        and name not in NON_ARMY
                    ):
                        facts[side]["lost:" + group].append(tick)
                del entities[unit]
            elif kind == "SUnitTypeChangeEvent":
                updated = canonical(clean(event["m_unitTypeName"]))
                if (
                    complete
                    and not illusion
                    and side in facts
                    and category(name) is None
                ):
                    delivery(facts[side], tick, category(updated), updated)
                entities[unit] = (side, updated, complete, illusion)
            elif kind == "SUnitDoneEvent" and not complete:
                entities[unit] = (side, name, True, illusion)
                if side in facts and not illusion:
                    delivery(facts[side], tick, category(name), name)
            elif kind == "SUnitOwnerChangeEvent":
                entities[unit] = (event["m_controlPlayerId"], name, complete, illusion)
    return facts


def delivery(facts, tick, group, name):
    if group == "workers":
        facts["workers"].append(tick)
    elif group == "units" and name not in NON_ARMY:
        facts["army"].append(tick)


def observed(series, tick, before):
    """Count events in the half-open interval (before, tick]."""
    return bisect_right(series, tick) - bisect_right(series, before)


def delivery_review(series, tick, workers_at_start):
    """Record replay outcomes for the review, outside the inference features."""
    losses = {}
    first_loss = None
    for group in ("workers", "bases"):
        ticks = series.get(f"lost:{group}", ())
        start = bisect_right(ticks, tick)
        end = bisect_right(ticks, tick + STEP)
        losses[group] = {
            "prior": start - bisect_right(ticks, tick - STEP),
            "during": end - start,
        }
        if start < end and (first_loss is None or ticks[start] < first_loss):
            first_loss = ticks[start]
    if first_loss is None and (workers_at_start or not losses["workers"]["prior"]):
        return None
    return {
        "workers_at_start": workers_at_start,
        "losses": losses,
        "first_loss": first_loss,
    }


def sample_rows(
    record, snapshots, facts, capacity=None, *, opponent=None, through=THROUGH
):
    horizon = min(record["through"], record.get("end", record["through"]), through)
    series = defaultdict(list, facts)
    known = (
        set(MECHANICS[record["matchup"][0]])
        if record.get("events") is not None
        else set()
    )
    if "mechanics_available" in record:
        known &= set(record["mechanics_available"])
    targets_seen = defaultdict(list)
    for event in record.get("events") or ():
        name = event["mechanic"]
        # Chrono and scan have decoded commands without dependable tracker receipts.
        status = "attempt" if name in ATTEMPTS else "confirmed"
        if event["status"] == status and name in known:
            series[action_name(name)].append(event["tick"])
        if (
            event["status"] == "attempt"
            and name in known
            and (target := event.get("target_type"))
        ):
            group = category(target) or "other"
            targets_seen[f"{name}:{group}"].append(event["tick"])
    known = {action_name(name) for name in known}
    for name in known:
        series[name].sort()
    for ticks in targets_seen.values():
        ticks.sort()
    banks = series["bank"]
    bank_ticks = [tick for tick, _ in banks]
    roster_ticks = [tick for tick, _ in snapshots]
    opportunities = record.get("opportunities") or []
    opportunity_ticks = [row["tick"] for row in opportunities]
    for tick in range(STEP, horizon - STEP + 1, STEP):
        roster = snapshots[bisect_right(roster_ticks, tick) - 1][1]
        bank_index = bisect_right(bank_ticks, tick) - 1
        bank = banks[bank_index][1] if bank_index >= 0 else {}
        opportunity_index = bisect_right(opportunity_ticks, tick) - 1
        casters = (
            opportunities[opportunity_index]["count"] if opportunity_index >= 0 else {}
        )
        future = tick + STEP
        count = Counter()
        for name, amount in roster.items():
            count[category(name)] += amount
        halls = sum(roster.get(name, 0) for name in WORKER_PRODUCERS)
        facilities = sum(roster.get(name, 0) for name in ARMY_PRODUCERS)
        prior = {
            kind: observed(series[kind], tick, tick - STEP)
            for kind in ("workers", "army", "expansion", *sorted(known))
        }
        starts = observed(series["expansion"], tick, 0)
        since_delivery = {}
        for name in ("workers", "army"):
            delivered = bisect_right(series[name], tick)
            if delivered:
                since_delivery[f"seconds_since:{name}"] = (
                    tick - series[name][delivered - 1]
                ) / FPS
        features = {
            f"match={record['matchup']}": 1,
            f"clock={tick // STEP}": 1,
            "minutes": tick / (2 * STEP),
            **{f"roster:{name}": n for name, n in roster.items()},
            **{f"count:{name}": n for name, n in count.items()},
            **{f"bank:{name}": n for name, n in bank.items()},
            **{f"recent:{name}": n for name, n in prior.items()},
            **since_delivery,
            **{f"known:{name}": 1 for name in known},
            **{
                f"targets:{name}": n
                for name, ticks in targets_seen.items()
                if (n := observed(ticks, tick, tick - STEP))
            },
            **{f"casters:{name}": n for name, n in casters.items()},
            "halls": halls,
            "facilities": facilities,
            "expansions_started": starts,
        }
        context = None
        if opponent is not None:
            economic_damage = {}
            for direction, source in (("lost", facts), ("dealt", opponent)):
                economic_damage[direction] = 0
                for group in DAMAGE_GROUPS:
                    ticks = source.get(f"lost:{group}", ())
                    recent = observed(ticks, tick, tick - STEP)
                    features[f"recent:{direction}:{group}"] = recent
                    features[f"total:{direction}:{group}"] = bisect_right(ticks, tick)
                    if group in ("workers", "bases"):
                        economic_damage[direction] += recent
            production = bisect_right(series["production_started"], tick)
            features["production_started"] = production
            context = {
                "expansions_started": starts,
                "production_started": production,
                "economic_damage": economic_damage,
                "recent_damage": {
                    f"{direction}:{group}": features[f"recent:{direction}:{group}"]
                    for direction in ("lost", "dealt")
                    for group in DAMAGE_GROUPS
                },
            }
        if capacity is not None:
            features.update(capacity[tick])
            if record.get("build") is not None:
                features[f"build={record['build']}"] = 1
            for group in ("workers", "units"):
                kind = "lost:" + group
                features[f"recent:{kind}"] = observed(series[kind], tick, tick - STEP)
        workers = observed(series["workers"], future, tick)
        field = observed(series["army"], future, tick)
        metrics = {
            "workers": workers,
            "field": field,
            "expansions": observed(series["expansion"], future, tick),
        }
        labels = {"expansion": bool(metrics["expansions"])}
        if halls:
            labels["worker_gap"] = workers < halls
        worker_review = (
            delivery_review(series, tick, count["workers"]) if halls else None
        )
        if facilities:
            labels["production_gap"] = field == 0
        labels.update(
            {name: bool(observed(series[name], future, tick)) for name in known}
        )
        yield {
            "sha": record["sha"],
            "side": record["side"],
            "matchup": record["matchup"],
            "tick": tick,
            "features": features,
            "labels": labels,
            "casters_at_start": dict(casters),
            "observed": metrics,
            "eligible": {
                "completed_worker_halls": halls,
                "completed_army_sites": facilities,
            },
            "cohort": record.get("cohort"),
            "patch": record.get("build"),
            **({"worker_delivery_review": worker_review} if worker_review else {}),
            **({"expansion_context": context} if context is not None else {}),
            **{
                k: record[k]
                for k in (
                    "id",
                    "seed",
                    "book",
                    "opening_matched",
                    "path",
                    "map",
                    "spawn",
                )
                if k in record
            },
        }


def capacity_features(events, tick, races):
    """Measure only exposure and deliveries observable by a decision loop.

    Rebuilding the production index from the prefix also prevents a future
    delivery lacking a producer tag from suppressing today's worker-gap feature.
    The report's slot end is clipped at the decision clock inside window().
    """
    sides = production_tracker(
        takewhile(lambda event: event["_gameloop"] <= tick, events), through=tick
    )
    result = {}
    for side, race in races.items():
        data = sides[side]
        history = production_window(data, race, max(0, tick - STEP) / FPS, tick / FPS)
        features = {}
        for group, measurements in history["facilities"].items():
            for key, value in measurements.items():
                if value is not None:
                    features[f"capacity:{group}:{key}"] = value
        if race == "Zerg":
            features["capacity:larva_equivalents"] = sum(
                count * ZERG_LARVA_CONSUMED.get(name, 0)
                for name, count in history["units"].items()
            )
            if history["larva_per_hatch_minute"] is not None:
                features["capacity:larva_per_hatch_minute"] = history[
                    "larva_per_hatch_minute"
                ]
        else:
            features["capacity:worker_links_complete"] = int(not data["unlinked"])
            for name in ("worker_gap_seconds", "longest_gap_seconds"):
                if history[name] is not None:
                    features[f"capacity:{name}"] = history[name]
            for group, gaps in history["production_gaps"].items():
                features[f"capacity:{group}:finished_gaps"] = len(gaps)
                features[f"capacity:{group}:finished_gap_seconds"] = sum(
                    gap["excess_seconds"] for gap in gaps
                )
        result[side] = features
    return result


def replay_rows(records, *, capacity_context=False, through=THROUGH):
    through = min(max(row["through"] for row in records), through)
    path = Path(records[0]["path"])
    if sha256(path) != records[0]["sha"]:
        raise ValueError(f"macro export no longer matches {path}")
    _, _, _, _, stream = _tracker_data(path)
    events = list(takewhile(lambda event: event["_gameloop"] <= through, stream))
    if any(r.get("split") == "quiet" for r in records):
        starts = {
            e["m_controlPlayerId"]: (e["m_x"], e["m_y"])
            for e in events
            if e["_gameloop"] == 0 and clean(e.get("m_unitTypeName")) in STARTING_HALLS
        }
        records = [dict(r, spawn=starts[r["side"]]) for r in records]
    facts = tracker_windows(events, through)
    snapshots = rosters(events, through)
    capacities = defaultdict(dict)
    if capacity_context:
        names = {"P": "Protoss", "T": "Terran", "Z": "Zerg"}
        races = {row["side"]: names[row["matchup"][0]] for row in records}
        for tick in range(STEP, through - STEP + 1, STEP):
            for side, metrics in capacity_features(events, tick, races).items():
                capacities[side][tick] = metrics
    return [
        sample
        for row in records
        for sample in sample_rows(
            row,
            snapshots[row["side"]],
            facts[row["side"]],
            capacities[row["side"]] if capacity_context else None,
            opponent=facts[3 - row["side"]],
            through=through,
        )
    ]


def collect(records, jobs, *, capacity_context=False, through=THROUGH):
    groups = defaultdict(list)
    for row in records:
        groups[row["sha"]].append(row)
    with ProcessPoolExecutor(max_workers=jobs) as pool:
        return [
            row
            for group in pool.map(
                partial(
                    replay_rows, capacity_context=capacity_context, through=through
                ),
                groups.values(),
                chunksize=4,
            )
            for row in group
        ]


def split_rows(pro, quiet):
    groups = {
        split: [r for r in pro if r["split"] == split]
        for split in ("train", "validation")
    }
    if len(pro) != sum(map(len, groups.values())):
        raise ValueError("unsupported pro split")
    groups["quiet"] = quiet
    digests = {name: {r["sha"] for r in rows} for name, rows in groups.items()}
    for before, after in (
        ("train", "validation"),
        ("train", "quiet"),
        ("validation", "quiet"),
    ):
        if overlap := digests[before] & digests[after]:
            raise ValueError(
                f"replay hashes overlap {before} and {after}: {len(overlap)}"
            )
    if not digests["train"] or not digests["validation"]:
        raise ValueError("need both pro training and held-out records")
    return groups


def matrix(rows, names, disabled=()):
    import torch

    disabled = set(disabled)
    return torch.tensor(
        [
            [
                row["features"].get(name, 0) if name not in disabled else 0
                for name in names
            ]
            for row in rows
        ],
        dtype=torch.float32,
    ).log1p()


def targets(rows):
    import torch

    y = torch.tensor(
        [[row["labels"].get(action, -1) for action in ACTIONS] for row in rows],
        dtype=torch.float32,
    )
    return y.clamp_min(0), y >= 0


def network(features):
    from torch import nn

    return nn.Sequential(
        nn.Linear(features, 32), nn.ReLU(), nn.Linear(32, len(ACTIONS))
    )


def mechanics_feature(name):
    return name.startswith(("known:", "casters:", "targets:")) or (
        name.startswith("recent:") and name.removeprefix("recent:") in MECHANIC_ACTIONS
    )


def fit(train, *, without_mechanics=False):
    import torch

    if not train:
        raise ValueError("training replays produced no complete forecast windows")
    torch.set_num_threads(2)
    torch.manual_seed(1700)
    names = sorted({name for row in train for name in row["features"]})
    disabled = [name for name in names if without_mechanics and mechanics_feature(name)]
    raw = matrix(train, names, disabled)
    scale = raw.std(0, unbiased=False).clamp_min(0.25)
    x = raw / scale
    y, mask = targets(train)
    positives = (y * mask).sum(0)
    eligible = mask.sum(0)
    learnable = (positives > 0) & (positives < eligible)
    mask &= learnable
    model = network(len(names))
    optimizer = torch.optim.AdamW(model.parameters(), lr=0.005)
    for _ in range(20):
        for ids in torch.randperm(len(train)).split(256):
            predicted = model(x[ids])
            loss = torch.nn.functional.binary_cross_entropy_with_logits(
                predicted, y[ids], reduction="none"
            )
            weights = mask[ids]
            objective = (loss * weights).sum() / weights.sum().clamp_min(1)
            optimizer.zero_grad()
            objective.backward()
            optimizer.step()
    return {
        "features": names,
        "scale": scale.tolist(),
        "disabled": disabled,
        "actions": list(ACTIONS),
        "trained_actions": [
            action for action, count in zip(ACTIONS, mask.sum(0)) if count
        ],
        "training_labels": {
            action: {"positives": int(pos), "eligible": int(valid)}
            for action, pos, valid in zip(ACTIONS, positives, eligible)
        },
        "horizon_loops": STEP,
        "weights": {k: v.tolist() for k, v in model.state_dict().items()},
    }


def predict(model, rows):
    import torch

    if not rows:
        return []
    torch.set_num_threads(2)
    if model["actions"] != list(ACTIONS) or model["horizon_loops"] != STEP:
        raise ValueError("incompatible model labels or clock")
    head = network(len(model["features"]))
    head.load_state_dict({k: torch.tensor(v) for k, v in model["weights"].items()})
    head.eval()
    with torch.inference_mode():
        x = matrix(rows, model["features"], model.get("disabled", ())) / torch.tensor(
            model["scale"]
        )
        scores = head(x).sigmoid().tolist()
    trained = set(model["trained_actions"])
    return [
        {key: score for key, score in zip(ACTIONS, row) if key in trained}
        for row in scores
    ]


def reference_rates(rows):
    buckets = defaultdict(lambda: defaultdict(Counter))
    for row in rows:
        condition = row["matchup"], row["tick"]
        for action, label in row["labels"].items():
            buckets[condition][action][label] += 1
            buckets[None][action][label] += 1
    return {
        key: {action: count[True] / count.total() for action, count in rates.items()}
        for key, rates in buckets.items()
    }


def baseline(rates, row):
    return rates[None] | rates.get((row["matchup"], row["tick"]), {})


def evaluate(rows, probabilities, rates):
    losses = defaultdict(lambda: defaultdict(list))
    for row, scores in zip(rows, probabilities, strict=True):
        prior = baseline(rates, row)
        for action, label in row["labels"].items():
            if action in scores and action in prior:
                losses[action][row["sha"]].append(
                    (label, (scores[action] - label) ** 2, (prior[action] - label) ** 2)
                )
    result = {}
    for action, games in losses.items():
        n = len(games)
        result[action] = {
            "games": n,
            "windows": sum(map(len, games.values())),
            "positives": sum(y for game in games.values() for y, _, _ in game),
            "brier": sum(
                sum(row[1] for row in game) / len(game) for game in games.values()
            )
            / n,
            "baseline_brier": sum(
                sum(row[2] for row in game) / len(game) for game in games.values()
            )
            / n,
        }
    return result


def score_slices(rows, probabilities, rates):
    by_match = defaultdict(list)
    by_opening = defaultdict(list)
    by_pressure = defaultdict(list)
    for row, scores in zip(rows, probabilities, strict=True):
        by_match[row["matchup"]].append((row, scores))
        if context := row.get("expansion_context"):
            by_pressure[pressure(context)].append((row, scores))
        if row.get("opening_matched") is not None:
            by_opening["matched" if row["opening_matched"] else "other"].append(
                (row, scores)
            )
    return {
        "all": evaluate(rows, probabilities, rates),
        "matchups": {
            key: evaluate(*zip(*group), rates)
            for key, group in sorted(by_match.items())
        },
        "pro_opening": {
            key: evaluate(*zip(*group), rates)
            for key, group in sorted(by_opening.items())
        },
        "pressure": {
            key: evaluate(*zip(*group), rates)["expansion"]
            for key, group in sorted(by_pressure.items())
            if any("expansion" in scores for _, scores in group)
        },
    }


def pressure(context):
    damage = context["economic_damage"]
    directions = "+".join(
        direction for direction in ("lost", "dealt") if damage[direction]
    )
    if directions:
        return directions
    return (
        "combat"
        if context["recent_damage"]["lost:units"]
        or context["recent_damage"]["dealt:units"]
        else "quiet"
    )


def expansion_key(row):
    """Match a pre-decision opening milestone and evidence of recent contact."""
    context = row["expansion_context"]
    starts = min(2, context["expansions_started"])
    early_production = int(starts == 0 and context["production_started"] > 0)
    return row["matchup"], row["tick"], starts, early_production, pressure(context)


def expansion_coverage(train):
    """Count training replays, with the retained professional prefix as evidence."""
    exact = defaultdict(dict)
    adjacent = defaultdict(dict)
    for row in train:
        if "expansion_context" not in row:
            continue
        key = expansion_key(row)
        matchup, tick, *context = key
        matched = row.get("opening_matched") is True
        positive = row["labels"]["expansion"]
        for bucket in (
            exact[key],
            *(adjacent[matchup, tick + delta, *context] for delta in (-STEP, 0, STEP)),
        ):
            had_prefix, had_expansion = bucket.get(row["sha"], (False, False))
            bucket[row["sha"]] = (
                had_prefix or matched,
                had_expansion or (matched and positive),
            )
    summary = {}
    for key in exact.keys() | adjacent.keys():
        for scope, buckets in (("same_clock", exact), ("adjacent_clock", adjacent)):
            games = buckets.get(key, {})
            matched = sum(prefix for prefix, _ in games.values())
            expansions = sum(label for _, label in games.values())
            if scope == "adjacent_clock" or (
                matched >= MIN_EXPANSION_GAMES and expansions >= MIN_PREFIX_EXPANSIONS
            ):
                summary[key] = {
                    "scope": scope,
                    "games": len(games),
                    "prefix_games": matched,
                    "prefix_expansion_games": expansions,
                }
                break
    return summary


def expansion_evidence(row, coverage):
    context = row.get("expansion_context")
    counts = coverage.get(expansion_key(row), {}) if context and coverage else {}
    matched = counts.get("prefix_games", 0)
    positives = counts.get("prefix_expansion_games", 0)
    if matched < MIN_EXPANSION_GAMES:
        reason = "limited_prefix_support"
    elif positives < MIN_PREFIX_EXPANSIONS:
        reason = "few_prefix_expansions"
    else:
        reason = "supported"
    return (
        {
            "scope": None,
            "games": 0,
            "prefix_games": 0,
            "prefix_expansion_games": 0,
        }
        | counts
        | {"status": reason}
    )


def quiet_scores(rows, probabilities, rates, coverage=None):
    for row, scores in zip(rows, probabilities, strict=True):
        prior = baseline(rates, row)
        outcomes = row["labels"]
        yield {
            **{key: value for key, value in row.items() if key != "features"},
            "forecast": {
                name: {
                    "model": round(score, 4),
                    "reference_rate": round(prior[name], 4),
                    "observed": outcomes[name],
                    "error": round(score - outcomes[name], 4),
                    **(
                        {"context_evidence": expansion_evidence(row, coverage)}
                        if name == "expansion" and "expansion_context" in row
                        else {}
                    ),
                }
                for name, score in scores.items()
                if name in prior and name in outcomes
            },
        }


def quiet_diffs(rows):
    """Join the two quiet arms at a shared start and forecast clock."""
    starts = defaultdict(dict)
    for row in rows:
        if row.get("id") is None or row.get("seed") is None or not row.get("cohort"):
            continue
        key = (
            row["id"],
            row["seed"],
            row["matchup"],
            row["tick"],
            row.get("map"),
            row.get("patch"),
        )
        if row["cohort"] in starts[key]:
            raise ValueError("duplicate quiet case and clock in cohort")
        starts[key][row["cohort"]] = row
    for _, versions in sorted(starts.items()):
        if "release" not in versions:
            continue
        old = versions["release"]
        for label, new in sorted(versions.items()):
            if label == "release":
                continue
            yield {
                **{k: new[k] for k in ("id", "seed", "matchup", "tick")},
                "candidate": label,
                "same_spawn": (
                    tuple(old["spawn"]) == tuple(new["spawn"])
                    if old.get("spawn") and new.get("spawn")
                    else None
                ),
                "map": old.get("map"),
                "previous_sha": old.get("sha"),
                "candidate_sha": new.get("sha"),
                "book": new.get("book"),
                "release": old["observed"],
                "candidate_observed": new["observed"],
                "observations_delta": {
                    key: new["observed"][key] - old["observed"][key]
                    for key in new["observed"]
                },
                "forecast_delta": {
                    name: round(score["model"] - old["forecast"][name]["model"], 4)
                    for name, score in new["forecast"].items()
                    if name in old["forecast"]
                },
            }


def read_jsonl(paths):
    return [
        json.loads(line)
        for path in paths
        for line in Path(path).read_text().splitlines()
        if line
    ]


def worker_delivery_notes(forecasts):
    lines = []
    for row in forecasts:
        evidence = row.get("worker_delivery_review")
        score = row["forecast"].get("worker_gap")
        if evidence is None or score is None:
            continue
        losses = evidence["losses"]
        first = evidence["first_loss"]
        workers_at_start = evidence["workers_at_start"]
        if not workers_at_start and losses["workers"]["prior"]:
            situation = "Workforce already gone"
        elif losses["workers"]["prior"] or losses["bases"]["prior"]:
            situation = "Economic losses continued"
        else:
            situation = "Economic losses began"
        minutes, seconds = divmod(round(row["tick"] / FPS), 60)
        births = row["observed"]["workers"]
        halls = row["eligible"]["completed_worker_halls"]
        delivery = f"{births}/{halls}" + (" (gap)" if score["observed"] else "")
        path = row.get("path")
        name = row.get("id") or (Path(path).stem if path else row["sha"])
        source = f"[{name}]({path})" if path else name
        lines.append(
            f"| {row['cohort'] or ''} | {source} | {minutes}:{seconds:02} | "
            f"{score['model']:.1%} | {delivery} | {workers_at_start} | "
            f"{losses['workers']['prior']} / {losses['bases']['prior']} | "
            f"{losses['workers']['during']} / {losses['bases']['during']} | "
            f"{first if first is not None else ''} | {situation} |"
        )
    if not lines:
        return ""
    return (
        "\n## Worker delivery during economic losses\n\n"
        "Delivery counts births against the hall count at the start. The loss columns "
        "count workers and town halls killed by the opponent. Losses after the decision "
        "are shown for replay review only. A gap can begin before the first loss.\n\n"
        "| Group | Drill | From | Gap forecast | Births / halls | Workers at start | "
        "Prior losses | Next 30s losses | First loss loop | Situation |\n"
        "|---|---|---:|---:|---:|---:|---:|---:|---:|---|\n" + "\n".join(lines) + "\n"
    )


def write_quiet(out, rows, forecasts, rates, validation, coverage=None):
    forecasts = list(quiet_scores(rows, forecasts, rates, coverage))
    if validation and forecasts:
        eligible = []
        extrapolations = {}
        reasons = Counter()
        for row in forecasts:
            score = row["forecast"].get("expansion", {})
            evidence = score.get("context_evidence", {})
            if evidence and evidence["status"] != "supported":
                eligible.append(
                    row
                    | {
                        "forecast": {
                            k: v for k, v in row["forecast"].items() if k != "expansion"
                        }
                    }
                )
                if score["model"] > 0.5 and not score["observed"]:
                    reasons[evidence["status"]] += 1
                    key = row["sha"], row["side"]
                    if key not in extrapolations or (
                        score["model"]
                        > extrapolations[key]["forecast"]["expansion"]["model"]
                    ):
                        extrapolations[key] = row
            else:
                eligible.append(row)
        text = review(eligible, validation)
        if extrapolations:
            limited = reasons["limited_prefix_support"]
            few = reasons["few_prefix_expansions"]
            text += (
                "\n## Expansion extrapolations\n\n"
                f"Of the {limited + few} unfulfilled expansion forecasts above 50% "
                f"listed for audit, {limited} windows had insufficient comparable prefix "
                f"games and {few} had fewer than {MIN_PREFIX_EXPANSIONS} games with an expansion. "
                "The table shows the largest disagreement per replay side. "
                "Economic losses count credited worker and town hall losses in the prior "
                "30 seconds.\n\n"
                "| Group | Drill | From | Model score | Economic losses, own / opposing | Prefix evidence |\n"
                "|---|---|---:|---:|---:|---|\n"
            )
            for row in extrapolations.values():
                score = row["forecast"]["expansion"]
                evidence = score["context_evidence"]
                damage = row["expansion_context"]["economic_damage"]
                m, s = divmod(round(row["tick"] / FPS), 60)
                text += (
                    f"| {row['cohort']} | [{row['id']}]({row['path']}) | {m}:{s:02} | "
                    f"{score['model']:.1%} | {damage['lost']} / {damage['dealt']} | "
                    f"{evidence['prefix_expansion_games']} expansion / "
                    f"{evidence['prefix_games']} prefix / "
                    f"{evidence['games']} games "
                    f"({evidence['status'].replace('_', ' ')}) |\n"
                )
        (out / "review.md").write_text(text + worker_delivery_notes(forecasts))
    for label, entries in (
        ("quiet", forecasts),
        ("quiet_diffs", quiet_diffs(forecasts)),
    ):
        with (out / f"{label}.jsonl").open("w") as stream:
            for row in entries:
                print(json.dumps(row, separators=(",", ":")), file=stream)


def apply_saved(weights, records, out, jobs):
    if not records:
        raise ValueError("need quiet records for frozen scoring")
    model = json.loads(weights.read_text())
    stored = json.loads(weights.with_name("reference_rates.json").read_text())
    if {row["sha"] for row in records} & set(stored["pro_hashes"]):
        raise ValueError("quiet records overlap frozen professional replays")
    rates = {None: stored["global"]} | {
        (matchup, tick): prior for matchup, tick, prior in stored["conditions"]
    }
    rows = collect(
        records,
        jobs,
        capacity_context=model.get("capacity_context", False),
        through=model.get("through_loop", THROUGH),
    )
    forecasts = predict(model, rows)
    out.mkdir(parents=True, exist_ok=True)
    result = score_slices(rows, forecasts, rates)
    (out / "evaluation.json").write_text(json.dumps(result, indent=2) + "\n")
    evidence = weights.with_name("evaluation.json")
    validation = (
        json.loads(evidence.read_bytes()).get("validation", {}).get("all")
        if evidence.exists()
        else None
    )
    coverage = {
        tuple(key): counts for key, counts in stored.get("expansion_coverage", ())
    }
    write_quiet(out, rows, forecasts, rates, validation, coverage)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--pro", action="append", help="pro mechanics JSONL")
    source.add_argument(
        "--weights", type=Path, help="frozen weights with sibling reference_rates.json"
    )
    parser.add_argument(
        "--quiet", action="append", default=[], help="quiet drill mechanics JSONL"
    )
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument(
        "--capacity-context",
        action="store_true",
        help="fit with prefix-only production capacity, delivery gaps, patch and recent losses",
    )
    args = parser.parse_args()
    quiet_records = read_jsonl(args.quiet)
    if args.weights:
        if args.capacity_context:
            parser.error(
                "--capacity-context applies to training; frozen weights select their own features"
            )
        apply_saved(args.weights, quiet_records, args.out, args.jobs)
        return
    groups = split_rows(read_jsonl(args.pro), quiet_records)
    # Follow the training export only. A longer validation game or drill
    # must never extend the model past the last trained decision.
    through = max(r["through"] for r in groups["train"]) // STEP * STEP
    rows = {
        key: collect(
            records, args.jobs, capacity_context=args.capacity_context, through=through
        )
        if records
        else []
        for key, records in groups.items()
    }
    if not rows["validation"]:
        raise ValueError("validation replays produced no complete forecast windows")
    model = fit(rows["train"])
    model["capacity_context"] = args.capacity_context
    model["through_loop"] = through
    rates = reference_rates(rows["train"])
    coverage = expansion_coverage(rows["train"])
    valid = predict(model, rows["validation"])
    quiet = predict(model, rows["quiet"])
    ablated = fit(rows["train"], without_mechanics=True)
    ablated_valid = predict(ablated, rows["validation"])
    ablated_quiet = predict(ablated, rows["quiet"])
    result = {
        "horizon_loops": STEP,
        "capacity_context": args.capacity_context,
        "coverage": {
            key: {"windows": len(group), "games": len({r["sha"] for r in group})}
            for key, group in rows.items()
        },
        "baseline": "Training matchup × clock frequency; falls back to training global frequency.",
        "weighting": "One score per replay, averaging its eligible windows first.",
        "training_labels": model["training_labels"],
        "validation": score_slices(rows["validation"], valid, rates),
        "quiet": score_slices(rows["quiet"], quiet, rates),
        "without_mechanics_features": {
            "excluded_features": ablated["disabled"],
            "validation": score_slices(rows["validation"], ablated_valid, rates),
            "quiet": score_slices(rows["quiet"], ablated_quiet, rates),
        },
    }
    args.out.mkdir(parents=True, exist_ok=True)
    rates_file = {
        "global": rates[None],
        "pro_hashes": sorted(
            {row["sha"] for row in groups["train"] + groups["validation"]}
        ),
        "conditions": [
            [key[0], key[1], value] for key, value in rates.items() if key is not None
        ],
        "expansion_coverage": sorted(coverage.items()),
    }
    for name, item in (
        ("evaluation", result),
        ("weights", model),
        ("reference_rates", rates_file),
    ):
        (args.out / f"{name}.json").write_text(json.dumps(item, indent=2) + "\n")
    write_quiet(
        args.out, rows["quiet"], quiet, rates, result["validation"]["all"], coverage
    )
    print(json.dumps(result["coverage"]), flush=True)


if __name__ == "__main__":
    main()
