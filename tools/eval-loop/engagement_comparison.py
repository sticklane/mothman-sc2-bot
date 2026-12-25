"""Compare paired native SC2 engagement policies using saved reports only."""

import argparse
import json
import math
from collections import Counter, defaultdict
from itertools import combinations, pairwise
from pathlib import Path

from front_comparison import charges_match, signature

CATEGORIES = ("none", "army", "economy", "technology", "upgrade")
VITALS = ("life", "shields", "energy")
ATTACK = {23, 3674}
FOLLOWUP_LOOPS = 8
SCORE_GROUPS = {
    **dict.fromkeys(
        (
            "killed_minerals",
            "killed_vespene",
            "lost_minerals",
            "lost_vespene",
            "friendly_fire_minerals",
            "friendly_fire_vespene",
        ),
        CATEGORIES,
    ),
    **dict.fromkeys(("total_damage_dealt", "total_damage_taken"), VITALS),
}


def check(condition, message):
    if not condition:
        raise ValueError(message)


def integer(value, minimum=0):
    return type(value) is int and value >= minimum


def numeric(value):
    return (type(value) is int and abs(value).bit_length() <= 1023) or (
        type(value) is float and math.isfinite(value)
    )


def tags(values):
    check(
        isinstance(values, list) and all(integer(t, 1) for t in values),
        "invalid tag list",
    )
    result = set(values)
    check(len(result) == len(values), "duplicate tag")
    return result


def delta_tree(before, after):
    if isinstance(before, dict):
        return {key: delta_tree(before[key], after[key]) for key in before}
    return None if before is None or after is None else after - before


def score_delta(report):
    start, end = report["initial_score"], report["score"]
    for score in (start, end):
        check(isinstance(score, dict), "missing score")
        check(
            integer(score["player_id"], 1)
            and integer(score["score_type"], 1)
            and type(score["total"]) is int,
            "invalid score perspective or total",
        )
    check(
        all(start[k] == end[k] for k in ("player_id", "score_type")),
        "score perspective changed",
    )
    rows = []
    for score in (start, end):
        row = {
            k: score[k]
            for k in ("total", "killed_value_units", "killed_value_structures")
        }
        check(
            all(numeric(row[k]) and row[k] >= 0 for k in row if k != "total"),
            "invalid killed value",
        )
        for name, fields in SCORE_GROUPS.items():
            group = score.get(name)
            check(
                group is None or isinstance(group, dict), f"invalid score group {name}"
            )
            group = group or {}
            row[name] = {key: group.get(key) for key in fields}
            for key, value in row[name].items():
                required = fields == VITALS and key in ("life", "shields")
                check(
                    (value is None and not required) or (numeric(value) and value >= 0),
                    f"invalid score counter {name}.{key}",
                )
        rows.append(row)
    delta = delta_tree(*rows)
    for key, value in delta.items():
        if key == "total":
            continue
        fields = value.values() if isinstance(value, dict) else (value,)
        check(
            all(v is None or v >= 0 for v in fields),
            f"cumulative score decreased: {key}",
        )
    return delta


def sample_units(rows, roster):
    result = {}
    for tag, x, y, hp, cooldown, order in rows:
        check(
            integer(tag, 1) and tag in roster and tag not in result,
            "invalid sampled tag",
        )
        # SC2 can report a fractional negative cooldown after a weapon
        # becomes ready. Only a positive value counts as firing evidence.
        check(
            all(numeric(v) for v in (x, y, hp, cooldown)) and hp >= 0,
            "invalid sampled position, health or cooldown",
        )
        if order is not None:
            ability, target, point = order
            check(
                integer(ability, 1)
                and integer(target)
                and (
                    point is None
                    or (not target and len(point) == 2 and all(map(numeric, point)))
                ),
                "invalid observed order",
            )
        result[tag] = (hp, cooldown, order)
    return result


def order_target(value, message):
    check(
        value is None
        or (integer(value, 1) and value < 2**64)
        or (isinstance(value, list) and len(value) == 2 and all(map(numeric, value))),
        message,
    )
    return tuple(value) if isinstance(value, list) else value


def validate_orders(front, ticks, guards):
    orders = front["orders"]
    trace = []
    for tick, ability, selection, target, queued in orders:
        check(
            tick in ticks
            and tick < ticks[-1]
            and integer(ability, 1)
            and tags(selection) <= guards
            and bool(selection)
            and type(queued) is bool,
            "invalid command",
        )
        trace.append(
            (
                tick,
                ability,
                tuple(selection),
                order_target(target, "invalid command target"),
            )
        )
    check([t[0] for t in trace] == sorted(t[0] for t in trace), "commands out of order")
    check(
        front["commands"] == len(orders)
        and front["first_order"] == (orders[0][0] if orders else None),
        "command receipt disagrees with order trace",
    )
    proposed_frames, admitted_frames = [], set()
    known, legacy = Counter(), Counter()
    partial = whole = 0
    for row in front["admissions"]:
        tick, ability = row["tick"], row["ability"]
        proposed, eligible, admitted = (
            tags(row[k]) for k in ("proposed", "eligible", "admitted")
        )
        check(
            tick in ticks
            and tick < ticks[-1]
            and integer(ability, 1)
            and admitted <= eligible <= proposed <= guards,
            "invalid admission",
        )
        has_target = "target" in row
        target = (
            order_target(row["target"], "invalid admission target")
            if has_target
            else None
        )
        omitted = set()
        whole_reason = False
        for tag, reason in row["omissions"]:
            check(
                (tag is None or (integer(tag, 1) and tag in proposed))
                and isinstance(reason, str)
                and bool(reason),
                "invalid admission omission",
            )
            if tag is None:
                whole_reason = True
            else:
                omitted.add(tag)
        check(
            (not whole_reason or not admitted)
            and (whole_reason or omitted == proposed - admitted),
            "omissions disagree with admission",
        )
        proposed_frames.append(tick)
        if admitted:
            admitted_frames.add(tick)
            command = (tick, ability, tuple(row["admitted"]))
            if has_target:
                known[(*command, target)] += 1
            else:
                legacy[command] += 1
            partial += proposed != admitted
        else:
            whole += 1
    receipts = Counter(trace)
    remaining = Counter()
    for (tick, ability, selection, target), count in (receipts - known).items():
        remaining[(tick, ability, selection)] += count
    check(
        proposed_frames == sorted(proposed_frames)
        and front["proposed_frames"] == len(set(proposed_frames))
        and front["first_proposal"] == (proposed_frames[0] if proposed_frames else None)
        and front["unfunded_or_filtered_frames"]
        == len(set(proposed_frames) - admitted_frames)
        and known <= receipts
        and legacy == remaining,
        "admissions disagree with command receipts",
    )
    return {"partial": partial, "whole": whole}


def denied_unit_attack_followup(admissions, own_samples):
    denied = [
        row for row in admissions if not row["admitted"] and row["ability"] in ATTACK
    ]
    if not any("target" in row for row in admissions) or any(
        "target" not in row for row in denied
    ):
        return None

    attempts = {
        (row["tick"], tag, row["target"])
        for row in denied
        if integer(row["target"], 1)
        for tag in row["proposed"]
    }
    result = dict.fromkeys(
        (
            "missing_actor_at_denial",
            "already_attacking_target",
            "cooldown_rises_within_8_loops",
            "already_attacking_target_with_cooldown_rise",
            "incomplete_followup",
        ),
        0,
    )
    result["actor_attempts"] = len(attempts)
    for tick, tag, target in attempts:
        current = own_samples[tick].get(tag)
        order = current[2] if current else None
        matches = bool(order and order[0] in ATTACK and order[1] == target)
        result["already_attacking_target"] += matches
        result["missing_actor_at_denial"] += current is None

        # A rise relative to the denial sample or the next sample is evidence
        # of firing, regardless of which target the unit actually fired at.
        observed = [current] + [
            own_samples.get(t, {}).get(tag)
            for t in range(tick + 4, tick + FOLLOWUP_LOOPS + 1, 4)
        ]
        rose = any(
            a is not None and b is not None and b[1] > 0 and b[1] > a[1] + 0.05
            for a, b in pairwise(observed)
        )
        result["cooldown_rises_within_8_loops"] += rose
        result["already_attacking_target_with_cooldown_rise"] += matches and rose
        result["incomplete_followup"] += not rose and any(v is None for v in observed)
    return result


def summarize_front(front, expected_ticks, forces):
    guards, attackers = tags(front["guards"]), tags(front["attackers"])
    check(
        (len(guards), len(attackers)) == forces
        and not guards & attackers
        and len(front["initial"]) == sum(forces)
        and integer(front["camera_visits"], 1),
        "invalid front roster",
    )
    check(
        len(front["samples"]) == len(expected_ticks)
        and all(
            sample[0] == tick for sample, tick in zip(front["samples"], expected_ticks)
        ),
        "observation samples out of order or incomplete",
    )
    omissions = validate_orders(front, expected_ticks, guards)
    losses, kills = tags(front["guards_lost"]), tags(front["confirmed_kills"])
    check(losses <= guards and kills <= attackers, "death outside its front roster")
    deaths = {tag: front["death_ticks"].get(str(tag)) for tag in losses | kills}
    check(
        len(deaths) == len(front["death_ticks"])
        and all(v in expected_ticks for v in deaths.values()),
        "invalid death ticks",
    )
    last_seen, fired, first_order, first_cooldown = {}, set(), None, None
    own_samples = {}
    for tick, own, enemy in front["samples"]:
        own = sample_units(own, guards)
        own_samples[tick] = own
        enemy = sample_units(enemy, attackers)
        if tick == expected_ticks[0]:
            check(own.keys() == guards, "initial guard observations incomplete")
        for tag, (hp, _, _) in (own | enemy).items():
            check(
                tag not in deaths or tick <= deaths[tag],
                "observed unit after its death",
            )
            last_seen[tag] = (tick, hp)
        for tag, (_, cooldown, order) in own.items():
            if order is not None and first_order is None:
                first_order = tick
            if cooldown > 0:
                fired.add(tag)
                if first_cooldown is None:
                    first_cooldown = tick
    check(
        fired == tags(front["fired_tags"])
        and first_order == front["first_observed_order"]
        and first_cooldown == front["first_cooldown"],
        "observed orders or fired tags disagree with samples",
    )
    if front["first_damage"] is not None:
        check(
            front["first_damage"] in expected_ticks,
            "first damage is outside the samples",
        )

    def final_status(tag):
        if tag in deaths:
            return "dead"
        if tag in last_seen and last_seen[tag][0] == expected_ticks[-1]:
            return "alive"
        return "unknown"

    return {
        "guard_deaths": len(losses),
        "guard_survivors": sorted(
            tag for tag in guards if final_status(tag) == "alive"
        ),
        "confirmed_attacker_deaths": sorted(kills),
        "visible_attacker_survivors": sorted(
            tag for tag in attackers if final_status(tag) == "alive"
        ),
        "unknown_attackers": sorted(
            tag for tag in attackers if final_status(tag) == "unknown"
        ),
        "fired_tags": sorted(fired),
        "omissions": omissions,
        "denied_unit_attack_followup": denied_unit_attack_followup(
            front["admissions"], own_samples
        ),
        "units": {
            tag: {
                "status": final_status(tag),
                "death_tick": deaths.get(tag),
                "last_seen": last_seen.get(tag, (None, None))[0],
                "last_seen_hp_and_shields": last_seen.get(tag, (None, None))[1],
                "loops_alive_observed": (
                    deaths.get(tag, last_seen.get(tag, (expected_ticks[0], None))[0])
                    - expected_ticks[0]
                    if tag in deaths or tag in last_seen
                    else None
                ),
            }
            for tag in sorted(guards | attackers)
        },
    }


def summarize(report):
    issued, completed = report["issued"], report["completed"]
    end_tick = report.get("end_tick", completed)
    forces = tuple(report.get("forces", (2, 3)))
    check(
        report["status"] == "verified"
        and report["active_site"] is None
        and integer(report["started"], 1)
        and integer(report["workers"], 1)
        and report["workers"] == report["started"] + 1
        and integer(issued)
        and integer(completed)
        and completed > issued
        and (completed - issued) % 4 == 0
        and integer(end_tick, completed)
        and end_tick < 2**32
        and (end_tick - completed) % 4 == 0
        and len(forces) == 2
        and all(integer(n, 1) for n in forces)
        and integer(report["camera_moves"], 1),
        "incomplete worker opening or invalid observation interval",
    )
    fronts = report["fronts"]
    check(
        isinstance(fronts, list) and 1 <= len(fronts) <= 5, "invalid number of fronts"
    )
    ticks = range(issued + 4, end_tick + 1, 4)
    sites = [summarize_front(front, ticks, forces) for front in fronts]
    roster = [
        tag for front in fronts for key in ("guards", "attackers") for tag in front[key]
    ]
    check(len(set(roster)) == len(roster), "overlapping front rosters")
    check(
        charges_match(report)
        and report["charged_events"] == report["charged_effective"],
        "charged receipts disagree with commands and completed worker",
    )
    return {
        "score_delta": score_delta(report),
        "initial_score": report["initial_score"],
        "final_score": report["score"],
        "worker": {
            key: report[key]
            for key in ("started", "workers", "issued", "completed", "minerals")
        },
        "end_tick": end_tick,
        "forces": forces,
        "sites": sites,
        "totals": {
            "guard_deaths": sum(row["guard_deaths"] for row in sites),
            "guard_survivors": sum(len(row["guard_survivors"]) for row in sites),
            "confirmed_attacker_deaths": sum(
                len(row["confirmed_attacker_deaths"]) for row in sites
            ),
            "unknown_attackers": sum(len(row["unknown_attackers"]) for row in sites),
            "fired_guards": sum(len(row["fired_tags"]) for row in sites),
            "guard_loops_alive_observed": sum(
                row["units"][tag]["loops_alive_observed"]
                for row, front in zip(sites, fronts, strict=True)
                for tag in front["guards"]
            ),
            "partial_omissions": sum(row["omissions"]["partial"] for row in sites),
            "whole_omissions": sum(row["omissions"]["whole"] for row in sites),
            "combat_commands": sum(front["commands"] for front in fronts),
        },
    }


def first_order_change(before, after):
    by_tick = []
    for front in (before, after):
        timeline = defaultdict(list)
        for order in front["orders"]:
            timeline[order[0]].append(order)
        by_tick.append(timeline)
    baseline, candidate = by_tick
    for tick in sorted(baseline.keys() | candidate.keys()):
        if baseline[tick] != candidate[tick]:
            return {"tick": tick, "defend": baseline[tick], "policy": candidate[tick]}
    return None


def check_prefix(baseline, candidate, change):
    """Every front shares one intervention clock and one action budget."""
    end = change["tick"] if change else candidate["end_tick"]
    for site, (left, right) in enumerate(
        zip(baseline["fronts"], candidate["fronts"], strict=True), 1
    ):
        if [s for s in left["samples"] if s[0] <= end] != [
            s for s in right["samples"] if s[0] <= end
        ]:
            raise ValueError(f"front {site} observations differ through loop {end}")
    if "decisions" not in baseline and "decisions" not in candidate:
        return {"through": end, "coverage": "front_samples"}

    def history(report):
        rows = report.get("decisions")
        ticks = range(0, report["end_tick"] + 1, 4)
        check(
            isinstance(rows, list) and len(rows) == len(ticks),
            "incomplete decision history",
        )
        for tick, row in zip(ticks, rows, strict=True):
            check(
                isinstance(row, dict)
                and integer(row.get("tick"))
                and row["tick"] == tick
                and isinstance(row.get("observation"), str)
                and len(row["observation"]) == 16
                and all(c in "0123456789abcdef" for c in row["observation"])
                and isinstance(row.get("actions"), list)
                and all(
                    isinstance(a, list)
                    and len(a) == 2
                    and (a[0] is None or integer(a[0]))
                    and isinstance(a[1], str)
                    and a[1]
                    for a in row["actions"]
                )
                and isinstance(row.get("setup"), list)
                and all(isinstance(s, str) and s for s in row["setup"]),
                f"invalid decision history at loop {tick}",
            )
        counts = Counter(
            (step["tick"], source) for step in rows for source, _ in step["actions"]
        )
        expected = Counter(
            (order[0], site)
            for site, front in enumerate(report["fronts"], 2)
            for order in front["orders"]
        )
        expected[report["issued"], 1] += 1
        check(
            sum(count for (_, source), count in counts.items() if source is None)
            == report["camera_moves"]
            and {key: n for key, n in counts.items() if key[1] is not None} == expected,
            "decision history does not match action receipts",
        )
        setup = [(row["tick"], row["setup"]) for row in rows if row["setup"]]
        check(
            len(setup) == 1
            and setup[0][0] == report["issued"]
            and setup[0][1][0].startswith("spawn "),
            "missing or mistimed formation setup",
        )
        return rows

    for left, right in zip(history(baseline), history(candidate), strict=True):
        tick = left["tick"]
        if tick > end:
            break
        check(
            left["observation"] == right["observation"],
            f"player observations differ at loop {tick} before policy effects",
        )
        check(left["setup"] == right["setup"], f"setup changed at loop {tick}")
        if change and tick == end:
            # Site IDs start at 2. Camera and worker production must agree
            # even on the first frame where a combat order changes.
            sites = range(2, len(baseline["fronts"]) + 2)
            check(
                [a for a in left["actions"] if a[0] not in sites]
                == [a for a in right["actions"] if a[0] not in sites],
                f"noncombat action changed at loop {tick}",
            )
            check(
                left["actions"] != right["actions"],
                f"missing intervention at loop {tick}",
            )
        else:
            check(
                left["actions"] == right["actions"],
                f"earlier action changed at loop {tick}",
            )
    return {"through": end, "coverage": "player_history", "frames": end // 4 + 1}


def check_raid_exit(baseline, candidate, change):
    """Verify the first intervention across all simultaneous fronts."""
    prefix = check_prefix(baseline, candidate, change)
    end = change["tick"] if change else candidate["end_tick"]
    if not change:
        return prefix
    site = candidate["fronts"][change["site"] - 1]
    ability = {"assess-raid": 16, "break-off": 16, "stop-on-loss": 3665}[
        candidate["policy"]
    ]
    if not any(
        tick == end and command == ability and not queued
        for tick, command, _, _, queued in change["policy"]
    ):
        raise ValueError("first changed command did not release the raid")
    deaths = {int(tag) for tag, tick in site["death_ticks"].items() if tick <= end}
    if not deaths.intersection(site["guards"]) or deaths.intersection(
        site["attackers"]
    ):
        raise ValueError("raid release requires an unanswered local loss")
    return prefix


def compare(reports, *, include_raw=False):
    groups = defaultdict(dict)
    for report in reports:
        if not isinstance(report, dict):
            raise TypeError("expected a report object")
        policy = report["policy"]
        key = (
            report["race"],
            report["seed"],
            report["gap"],
            tuple(report.get("forces", [2, 3])),
            json.dumps(report.get("fixture"), sort_keys=True),
        )
        check(
            isinstance(key[0], str)
            and integer(key[1], 1)
            and numeric(key[2])
            and key[2] > 0
            and isinstance(policy, str)
            and bool(policy),
            "invalid race, seed, spacing or policy",
        )
        check(policy not in groups[key], f"duplicate {policy} for {key}")
        groups[key][policy] = report
    check(bool(groups), "no reports")
    result = []
    for (race, seed, gap, forces, fixture), runs in sorted(groups.items()):
        if len(runs) < 2 and any(
            key[:3] == (race, seed, gap) and key[3:] != (forces, fixture)
            for key in groups
        ):
            raise ValueError(f"unmatched setup for {(race, seed, gap)}")
        check(len(runs) >= 2, f"missing paired policy for {(race, seed, gap)}")
        policies = sorted(runs, key=lambda policy: (policy != "defend", policy))
        reference = runs[policies[0]]
        setup = signature(reference)
        summaries = {}
        for policy in policies:
            report = runs[policy]
            summary = summarize(report)
            check(
                signature(report) == setup
                and report["initial_score"] == reference["initial_score"],
                f"unmatched setup for {policy}",
            )
            summary["first_order_change_from_defend"] = (
                [
                    first_order_change(a, b)
                    for a, b in zip(
                        runs["defend"]["fronts"], report["fronts"], strict=True
                    )
                ]
                if "defend" in runs
                else None
            )
            changes = summary["first_order_change_from_defend"] or []
            summary["first_divergence"] = min(
                (
                    {"site": site, **change}
                    for site, change in enumerate(changes, 1)
                    if change
                ),
                key=lambda change: change["tick"],
                default=None,
            )
            if "defend" in runs and policy != "defend":
                change = summary["first_divergence"]
                verify = (
                    check_raid_exit
                    if policy in ("assess-raid", "break-off", "stop-on-loss")
                    else check_prefix
                )
                summary["matched_prefix"] = verify(runs["defend"], report, change)
                summary["first_changed_sites"] = [
                    site
                    for site, row in enumerate(changes, 1)
                    if row and change and row["tick"] == change["tick"]
                ]
            if include_raw:
                summary["raw"] = report
            summaries[policy] = summary
        result.append(
            {
                "race": race,
                "seed": seed,
                "gap": gap,
                "forces": forces,
                "fixture": json.loads(fixture),
                "binary_sha256": reference["binary_sha256"],
                "policies": summaries,
                "paired_deltas": [
                    {
                        "before": a,
                        "after": b,
                        "score": delta_tree(
                            summaries[a]["score_delta"], summaries[b]["score_delta"]
                        ),
                        "totals": delta_tree(
                            summaries[a]["totals"], summaries[b]["totals"]
                        ),
                    }
                    for a, b in combinations(policies, 2)
                ],
            }
        )
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", nargs="+", type=Path)
    parser.add_argument(
        "--include-raw", action="store_true", help="embed each original report"
    )
    args = parser.parse_args()
    try:
        reports = [json.loads(path.read_text()) for path in args.reports]
        result = compare(reports, include_raw=args.include_raw)
    except (OSError, ValueError, TypeError, KeyError, IndexError) as exc:
        parser.error(str(exc))
    print(
        json.dumps(
            {"inputs": [str(path) for path in args.reports], "groups": result},
            indent=2,
            allow_nan=False,
        )
    )


if __name__ == "__main__":
    main()
