"""Compare recorded real-SC2 duel arms with matching two-base release setups."""

import argparse
import json
import math
import re
from collections import Counter, defaultdict
from pathlib import Path

from assault_study import score
from loss_sources import BUILDINGS, UNITS
from native_match_review import RACES
from native_opening import sha256
from play_review import parse

ATTACK = {23, 3674}
MOVE = {16, 3794}
ABILITY = {
    ability: name
    for name, ids in (
        ("blink", (1442, 3687)),
        ("stim", (253, 380, 1683, 1684, 3675)),
        ("bile", (2338,)),
    )
    for ability in ids
}
WORKERS = {"probe", "scv", "drone", "drone-burrowed", "mule"}
ARMY_EXCLUSIONS = {name.replace("-", "") for name in WORKERS}
STRUCTURES = {name.lower() for name in BUILDINGS}
SETUP_FIELDS = (
    "xy",
    "workers",
    "attackers",
    "defenders",
    "positions",
    "miners",
    "dispatch",
    "mining_line",
    "hall_focus_loops",
    "setup_loop",
    "fight_loops",
    "shelter",
)
RESULT_FIELDS = (
    "workers_lost",
    "mining_uptime_pct",
    "local_deposits",
    "transfer_deposits",
    "accepted_targets",
    "attack_orders",
    "guard_cooldown_resets",
    "first_guard_reset_loop",
    "hall",
)
SPEC_FIELDS = (
    "race",
    "enemy_race",
    "terrain",
    "opponent_mode",
    "rival_sha256",
    "p1_spec",
    "p2_spec",
    "p1_upgrades",
    "p2_upgrades",
    "applied_p1_upgrade_ids",
    "applied_p2_upgrade_ids",
    "allow_macro",
    "p1_start_xy",
    "start_loop",
    "pass_net_econ_min",
)
INTERRUPTED_ENDS = {"early_match_end", "error", "timeout", "no_damage_stalemate"}


def slug(value):
    return re.sub(r"[^a-z0-9]", "", value.casefold())


def positions(unit):
    return unit["side"], unit["type"], unit["x"], unit["y"]


def units_at_release(run):
    start = run["fight_snapshots"]["start"]
    return {
        unit["tag"]: unit | {"side": side}
        for side in ("p1", "p2")
        for unit in start[side]
    }


def is_guard(unit):
    kind = unit["type"]
    return unit["side"] == "p1" and kind not in WORKERS and slug(kind) not in STRUCTURES


def setup(report, run):
    """Require matching observations, including exact saved facing at each line."""
    if not run.get("two_base_valid") or run.get("two_base_errors"):
        return None, "invalid_two_base_setup"
    if run.get("opponent_mode") == "self" and not run.get("rival_sha256"):
        return None, "unverified_rival"
    snapshot = run.get("fight_snapshots", {})
    initial = snapshot.get("start")
    if (
        not initial
        or initial.get("p2_source") != "owner"
        or initial.get("loop") != run["start_loop"]
        or initial.get("p2_loop") != run["start_loop"]
        or set(snapshot.get("flags", []))
        - {"energy_override", "health_override", "missing_end"}
    ):
        return None, "incomplete_release_snapshot"
    if not all(initial.get(side) for side in ("p1", "p2")):
        return None, "missing_release_units"
    lines = {}
    for site in ("main", "natural"):
        info = run.get("two_base_setup", {}).get(site, {})
        facing = run.get("two_base", {}).get(site, {}).get("release_facing")
        if (
            not isinstance(facing, list)
            or not facing
            or len(facing)
            != sum(info.get(key, 0) for key in ("workers", "defenders", "attackers"))
            or not all(math.isfinite(value) for value in facing)
            or not info.get("mining_line", {}).get("all_mining")
            or not all(key in info for key in ("xy", "positions", "miners", "dispatch"))
        ):
            return None, f"incomplete_{site}_release"
        lines[site] = {key: info[key] for key in SETUP_FIELDS if key in info}
        lines[site]["release_facing"] = facing
    release = [
        sorted(
            ({k: v for k, v in u.items() if k != "tag"} for u in initial[side]),
            key=lambda u: json.dumps(u, sort_keys=True),
        )
        for side in ("p1", "p2")
    ]
    return {
        "arena": [report["map"], report.get("engine")],
        "fixture": {key: run.get(key) for key in SPEC_FIELDS},
        "setup_flags": sorted(set(snapshot.get("flags", [])) - {"missing_end"}),
        "lines": lines,
        "release": release,
    }, None


def command_class(ability, target):
    if ability in ATTACK:
        if type(target) is int:
            return "target"
        if isinstance(target, list) and len(target) == 2:
            return "attack"
        return "other_attack"
    if ability in MOVE:
        return "move"
    return ABILITY.get(ability, "other")


def command_evidence(run):
    """Use actual selected tags and acknowledgements for the original guards."""
    initial = units_at_release(run)
    guards = {tag for tag, unit in initial.items() if is_guard(unit)}
    stable = {tag: positions(unit) for tag, unit in initial.items()}
    duplicates = {key for key, n in Counter(stable.values()).items() if n > 1}
    views = {row["command"]: row for row in run.get("p1_target_views", [])}
    receipts = run.get("p1_command_log")
    accepted, recipients, rejected = Counter(), Counter(), Counter()
    engaged = set()
    first_accepted = None
    trace = defaultdict(list)
    unknown = Counter()
    if receipts is None:
        return {"capture_available": False, "guard_count": len(guards)}, {}, unknown
    for index, (tick, ability, code, tags, target, queued) in enumerate(receipts):
        if not run["start_loop"] <= tick <= run["end_loop"]:
            continue
        selected = sorted(guards.intersection(tags))
        if not selected:
            continue
        kind = command_class(ability, target)
        if code != 1:
            rejected[kind] += 1
            continue
        accepted[kind] += 1
        detail = {
            "loop": tick,
            "ability": ability,
            "kind": kind,
            "selected_tags": selected,
            "target": target,
            "queued": queued,
            "target_observation": views.get(index),
        }
        if first_accepted is None:
            first_accepted = detail
        recipients[kind] += len(selected)
        if kind in ("target", "attack"):
            engaged.update(selected)
        actors = tuple(sorted(stable[tag] for tag in selected))
        if any(actor in duplicates for actor in actors) or len(selected) != len(
            set(tags)
        ):
            unknown[tick] += 1
            continue
        if type(target) is int:
            view = views.get(index, {})
            if target in stable and stable[target] not in duplicates:
                destination = ("unit", stable[target])
            elif all(k in view for k in ("alliance", "type", "point")):
                destination = (
                    "observed_unit",
                    view["alliance"],
                    view["type"],
                    tuple(view["point"]),
                )
            else:
                unknown[tick] += 1
                continue
        elif isinstance(target, list):
            destination = ("point", tuple(target))
        else:
            destination = ("none",)
        key = (ability, actors, destination, queued)
        trace[tick].append((key, detail))
    return (
        {
            "capture_available": True,
            "guard_count": len(guards),
            "guards_receiving_attack_order": len(engaged),
            "first_accepted_guard_order": first_accepted,
            "guard_identity_snapshot_loop": run["fight_snapshots"]["start"]["loop"],
            "accepted_guard_commands": accepted,
            "accepted_guard_recipients": recipients,
            "rejected_guard_commands": rejected,
            "unknown_comparison_commands": sum(unknown.values()),
        },
        trace,
        unknown,
    )


def first_difference(base, candidate):
    trace_a, unknown_a = base
    trace_b, unknown_b = candidate
    for tick in sorted(set(trace_a) | set(trace_b)):
        left = trace_a.get(tick, [])
        right = trace_b.get(tick, [])
        # Ordering within a frame can affect multiple actions on the same unit.
        if [key for key, _ in left] != [key for key, _ in right]:
            return {
                "loop": tick,
                "baseline": [cmd for _, cmd in left],
                "candidate": [cmd for _, cmd in right],
                "unresolved_commands_before_or_at_loop": [
                    sum(n for t, n in unknown.items() if t <= tick)
                    for unknown in (unknown_a, unknown_b)
                ],
            }
    return None


def front(scenario, point):
    bases = scenario["two_base_setup"]
    return min(
        ("main", "natural"), key=lambda site: math.dist(bases[site]["xy"], point)
    )


def army_deaths(kills):
    return [
        [row[0], row[1], row[2]]
        for row in kills
        if row[1] in (1, 2) and not row[6] and slug(row[2]) not in ARMY_EXCLUSIONS
    ]


def army_exchange(deaths, tick, end):
    """Average army value advantage from kills during the next ten game seconds."""
    horizon = 224  # 22.4 loops per game second at Faster.
    if end - tick < horizon:
        return None
    events = [
        (loop - tick, UNITS[kind] * (1 if owner == 2 else -1))
        for loop, owner, kind in deaths
        if tick < loop <= end
    ]
    # A kill at +20 removes firepower for longer than the same kill at +200.
    return {
        "score": sum(max(0, horizon - dt) * value for dt, value in events) / horizon,
        "at_5s": sum(v for dt, v in events if dt <= horizon // 2),
        "at_10s": sum(v for dt, v in events if dt <= horizon),
        "at_end": sum(v for _, v in events),
    }


def line_rewards(run, kills):
    """Estimate per-base trades only for two distinct, reconciled mining lines."""
    sites = ("main", "natural")
    lines = run.get("two_base", {})
    centers = [run.get("two_base_setup", {}).get(site, {}).get("xy") for site in sites]
    if (
        not all(site in lines for site in sites)
        or not all(
            point and len(point) == 2 and all(math.isfinite(v) for v in point)
            for point in centers
        )
        or centers[0] == centers[1]
    ):
        return None
    if any(lines[s].get("transfer_deposits", {}).get("loads") != 0 for s in sites):
        return None
    loads = [lines[s].get("local_deposits", {}).get("loads") for s in sites]
    if not all(type(n) is int and n >= 0 for n in loads) or sum(loads) * 5 != run.get(
        "minerals_gathered"
    ):
        return None
    results = {}
    for site, count in zip(sites, loads):
        local = [row for row in kills if front(run, row[3:5]) == site]
        own, foe = score(local, 1), score(local, 2)
        if (
            own["unpriced"]
            or foe["unpriced"]
            or own["worker_losses"] != lines[site].get("workers_lost")
        ):
            return None
        trade = foe["known_value"] - own["known_value"]
        results[site] = {
            "mined": count * 5,
            "trade": trade,
            "score": count * 5 + trade,
            # Keep the replay clock so a later switch cannot inherit earlier kills.
            "army_deaths": army_deaths(local),
        }
    return results


def read_run(path):
    report = json.loads(path.read_bytes())
    (run,) = report["scenarios"]
    (replay,) = sorted((path.parent / "replays").glob("*.SC2Replay"))
    digest = sha256(replay)
    expected = run.get("replay_sha256", report.get("replay_sha256"))
    if expected and digest != expected:
        raise ValueError("replay digest differs from report")
    game = parse(replay)
    expected_races = [run["race"], run["enemy_race"]]
    if (
        game["end"] != run["end_loop"]
        or [RACES[game["bases"][str(side)][0]] for side in (1, 2)] != expected_races
        or not slug(Path(report["map"]).stem).startswith(slug(game["map"]))
        or math.dist(game["bases"]["1"][1:3], run["p1_start_xy"]) >= math.sqrt(2)
    ):
        raise ValueError("replay and capture differ on clock, race, map or spawn")
    evidence, reason = setup(report, run)
    if evidence:
        evidence["engine_build"] = game["build"]
        evidence["opponent_name"] = game["names"][1]
        evidence["fixture"]["replay_version"] = game["patch"]
    if run.get("end_reason") in INTERRUPTED_ENDS or run.get("win_type") in (
        "error",
        "invalid_setup",
    ):
        reason = "interrupted_outcome"
        evidence = None
    kills = [
        row for row in game["kills"] if run["start_loop"] <= row[0] <= run["end_loop"]
    ]
    losses = {
        side: score(kills, player) for player, side in ((1, "friendly"), (2, "foe"))
    }
    report_abilities = run.get("p1_ability_accepted", {})
    lines = {
        site: {key: stats[key] for key in RESULT_FIELDS if key in stats}
        for site, stats in run.get("two_base", {}).items()
    }
    if run.get("fight_snapshots", {}).get("start"):
        commands, trace, unknown = command_evidence(run)
    else:
        commands, trace, unknown = {"capture_available": False}, {}, Counter()
    outcome = {
        "path": str(path),
        "scenario": run["id"],
        "seed": run["duel_seed"],
        "replay": str(replay),
        "replay_sha256": digest,
        "replay_digest_attested": bool(expected),
        "map": report["map"],
        "engine": report.get("engine"),
        "challenger": run.get("p1_bot", run.get("challenger")),
        "intervention_metadata": {
            key: run[key]
            for key in (
                "binary_sha256",
                "policy_sha256",
                "model_sha256",
                "policy",
                "applied_policy",
                "intervention",
            )
            if key in run
        },
        "start_loop": run["start_loop"],
        "end_loop": run["end_loop"],
        "two_base_valid": run.get("two_base_valid"),
        "setup_exclusion": reason,
        "two_base_errors": run.get("two_base_errors", []),
        "wiped_lines": run.get("wiped_lines", []),
        "result": run["win_type"],
        "end_reason": run["end_reason"],
        "lines": lines,
        "minerals_gathered": run.get("minerals_gathered"),
        "net_econ_score": run.get("net_econ_score"),
        "remaining_foes": run.get("p2_combat_alive_cnt"),
        "credited_losses": losses,
        "army_exchange": None
        if any(s["unpriced"] for s in losses.values())
        else army_exchange(army_deaths(kills), run["start_loop"], run["end_loop"]),
        "line_rewards": line_rewards(run, kills),
        "replacement_cost_advantage": losses["foe"]["known_value"]
        - losses["friendly"]["known_value"],
        "accepted_ability_commands": {
            name: sum(
                report_abilities.get(str(a), 0) for a in ABILITY if ABILITY[a] == name
            )
            for name in sorted(set(ABILITY.values()))
        },
        "guard_orders": commands,
    }
    return outcome, evidence, (trace, unknown)


def differences(base, candidate, parent=""):
    fields = []
    for key in sorted(base.keys() | candidate.keys()):
        left, right = base.get(key), candidate.get(key)
        if left == right:
            continue
        field = f"{parent}.{key}" if parent else key
        if isinstance(left, dict) and isinstance(right, dict):
            fields.extend(differences(left, right, field))
        else:
            fields.append(field)
    return fields


def compare(baseline, candidates):
    by_case = defaultdict(list)
    for run, signature, trace in baseline:
        by_case[run["scenario"], run["seed"]].append((run, signature, trace))
    results = []
    matched = set()
    for candidate, signature, trace in candidates:
        possible = by_case[candidate["scenario"], candidate["seed"]]
        exact = [
            row for row in possible if signature is not None and row[1] == signature
        ]
        row = {"candidate": candidate["path"], "baseline": None}
        if signature is None:
            row.update(status=candidate["setup_exclusion"])
        elif not possible:
            row.update(status="missing_baseline")
        elif len(exact) != 1:
            row.update(
                status="ambiguous_baseline" if exact else "unmatched_setup",
                alternatives=[
                    {
                        "path": run["path"],
                        "differences": differences(other, signature)
                        if other is not None
                        else [run["setup_exclusion"]],
                    }
                    for run, other, _ in exact or possible
                ],
            )
        else:
            control, _, other_trace = exact[0]
            row["baseline"] = control["path"]
            if control["replay_sha256"] == candidate["replay_sha256"]:
                row.update(status="same_replay")
            else:
                capture = (
                    control["guard_orders"]["capture_available"]
                    and candidate["guard_orders"]["capture_available"]
                )
                row.update(
                    status="paired",
                    first_detected_guard_order_change=first_difference(
                        other_trace, trace
                    )
                    if capture
                    else None,
                    order_capture_available_in_both=capture,
                    replacement_cost_advantage_delta=(
                        candidate["replacement_cost_advantage"]
                        - control["replacement_cost_advantage"]
                    ),
                )
                matched.add(control["path"])
        results.append(row)
    return results, [
        run["path"] for run, _, _ in baseline if run["path"] not in matched
    ]


def load(folder):
    runs, errors = [], []
    for path in sorted(folder.glob("*/arena.json")):
        try:
            runs.append(read_run(path))
        except (KeyError, OSError, TypeError, ValueError) as error:
            errors.append({"path": str(path), "error": str(error)})
    if not runs and not errors:
        errors.append({"path": str(folder), "error": "no */arena.json captures found"})
    return runs, errors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    baseline, errors_a = load(args.baseline)
    candidate, errors_b = load(args.candidate)
    comparisons, unmatched_baseline = compare(baseline, candidate)
    report = {
        "baseline": [row[0] for row in baseline],
        "candidate": [row[0] for row in candidate],
        "comparisons": comparisons,
        "unmatched_baseline": unmatched_baseline,
        "input_errors": errors_a + errors_b,
        "notes": [
            "Paired means the recorded setups match. Hidden engine state and unsampled cooldowns may still differ.",
            "The first detected change compares accepted original-guard commands with resolvable selections and targets.",
            "An order difference establishes a difference in captured commands. It cannot alone attribute it to a policy.",
            "Guard cooldown resets indicate firing, not hits. Accepted command counts do not measure decision quality.",
            "Replacement cost uses enemy-credited tracker losses. It excludes uncredited deaths and unknown prices.",
        ],
    }
    payload = json.dumps(report, indent=2) + "\n"
    if args.out:
        args.out.write_text(payload)
    else:
        print(payload, end="")
    return bool(errors_a or errors_b)


if __name__ == "__main__":
    raise SystemExit(main())
