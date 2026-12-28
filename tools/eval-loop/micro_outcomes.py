"""Summarize three duel arms on the same verified scenarios and receipt coverage."""

import argparse
import json
from collections import Counter, defaultdict
from itertools import combinations
from pathlib import Path
from statistics import mean

from loss_sources import UNITS, WORKERS
from micro_imitation import ACTIONS, vocabulary
from micro_receipts import capture_games, game_receipts, load
from micro_transfer import is_guard, read_run

ARMS = ("baseline", "frozen", "updated")
RACES = ("Protoss", "Terran", "Zerg")


def key_text(key):
    return f"{key[0]}@{key[1]}"


def read_arm(folder):
    runs, invalid, receipt_errors = {}, {}, {}
    kinds = None
    for path in sorted(folder.glob("*/arena.json")):
        key = (path.parent.name, None)
        try:
            (row,) = load(path)["scenarios"]
            key = (row["id"], row["duel_seed"])
            outcome, setup, _ = read_run(path)
            if (
                not outcome["two_base_valid"]
                or outcome["setup_exclusion"] == "interrupted_outcome"
            ):
                raise ValueError(
                    outcome["setup_exclusion"] or "invalid two-base outcome"
                )
        except (KeyError, OSError, TypeError, ValueError) as error:
            invalid[key] = {"path": str(path), "error": str(error)}
            continue
        if key in runs or key in invalid:
            runs.pop(key, None)
            invalid[key] = {"path": str(path), "error": "duplicate scenario and seed"}
            continue
        run = runs[key] = {
            "row": row,
            "outcome": outcome,
            "setup": setup,
            "receipts": None,
        }
        try:
            captures = list(capture_games(path.parent))
            if not captures:
                raise ValueError("no verified receipt capture")
            ((game_map, capture_row, game, frames),) = captures
            if (
                game["sha"] != outcome["replay_sha256"]
                or not (frames / "sent.json").is_file()
            ):
                raise ValueError(
                    "receipt capture lacks a verified replay or command log"
                )
            if kinds is None:
                kinds = set(vocabulary().values())
            weights = Counter()
            for receipt in game_receipts(game_map, capture_row, game, frames, kinds):
                weights[receipt["label"]] += receipt["weight"]
            run["receipts"] = weights
        except (KeyError, OSError, TypeError, ValueError) as error:
            receipt_errors[key_text(key)] = str(error)
    return runs, invalid, receipt_errors


def worker_cost(loss):
    return sum(
        UNITS[name] * count for name, count in loss["losses"].items() if name in WORKERS
    )


def outcomes(runs):
    totals = Counter()
    mining = {"main": [], "natural": []}
    halls = {"main": Counter(), "natural": Counter()}
    workers_by_line = Counter()
    for run in runs:
        out, row = run["outcome"], run["row"]
        friendly = out["credited_losses"]["friendly"]
        foe = out["credited_losses"]["foe"]
        trade = out["replacement_cost_advantage"]
        workers = row["workers_lost"]
        totals.update(
            {
                "economy_passes": out["result"] == "econ_pass",
                "minerals_gathered": out["minerals_gathered"],
                "worker_losses": workers,
                "credited_friendly_worker_losses": friendly["worker_losses"],
                "credited_foe_worker_losses": foe["worker_losses"],
                "credited_friendly_loss_cost": friendly["known_value"],
                "credited_foe_loss_cost": foe["known_value"],
                "credited_trade": trade,
                "credited_trade_excluding_both_worker_costs": trade
                + worker_cost(friendly)
                - worker_cost(foe),
                "credited_trade_after_all_friendly_worker_costs": (
                    trade - UNITS["Probe"] * max(0, workers - friendly["worker_losses"])
                ),
            }
        )
        for site, samples in mining.items():
            line = out["lines"].get(site, {})
            uptime = line.get("mining_uptime_pct")
            if uptime is not None:
                samples.append(uptime)
            workers_by_line[site] += line.get("workers_lost", 0)
            state = (line.get("hall") or [{}])[-1].get("state")
            halls[site][
                "survived"
                if state in ("grounded", "flying")
                else "destroyed"
                if state == "destroyed"
                else "unknown"
            ] += 1
    return {
        "runs": len(runs),
        "totals": totals,
        "lines": {
            site: {
                "mean_mining_uptime_pct": round(mean(samples), 2) if samples else None,
                "mining_samples": len(samples),
                "worker_losses": workers_by_line[site],
                "hall_outcomes": dict(halls[site]),
            }
            for site, samples in mining.items()
        },
    }


def distribution(runs):
    counts = Counter()
    for run in runs:
        counts.update(run["receipts"])
    volume = counts.total()
    return {
        "runs": len(runs),
        "weighted_commands": round(volume, 6),
        "weights": {label: round(counts[label], 6) for label in ACTIONS},
        "pct": {label: round(100 * counts[label] / volume, 2) for label in ACTIONS}
        if volume
        else None,
    }


def matched(runs):
    return all(
        run["setup"] is not None and run["setup"] == runs[0]["setup"] for run in runs
    ) and len({run["outcome"]["replay_sha256"] for run in runs}) == len(runs)


def defender_roster(row):
    counts = row.get("p1_start_types")
    if not counts:
        units = row.get("fight_snapshots", {}).get("start", {}).get("p1", [])
        counts = Counter(unit["type"] for unit in units)
    if (
        not isinstance(counts, dict)
        or not counts
        or any(type(count) is not int or count < 0 for count in counts.values())
    ):
        return "unknown"
    guards = sorted(
        kind
        for kind, count in counts.items()
        if count > 0 and is_guard({"side": "p1", "type": kind})
    )
    return " + ".join(guards) or "no guards"


def summarize(arms, invalid, receipt_errors):
    present = set.union(*(set(arms[name]) | set(invalid[name]) for name in ARMS))
    missing = {
        name: sorted(
            key_text(key) for key in present - arms[name].keys() - invalid[name].keys()
        )
        for name in ARMS
    }
    common = sorted(set.intersection(*(set(arms[name]) for name in ARMS)))
    conflicts = []
    fixture_conflicts = []
    groups = {race: [] for race in RACES}
    rosters = defaultdict(list)
    for key in common:
        races = {arms[name][key]["row"]["race"] for name in ARMS}
        if len(races) != 1 or not races <= groups.keys():
            conflicts.append(key_text(key))
            continue
        fixtures = [
            [
                arms[name][key]["outcome"]["map"],
                *(
                    arms[name][key]["row"].get(field)
                    for field in (
                        "enemy_race",
                        "opponent_mode",
                        "p1_start_xy",
                        "start_loop",
                        "p2_bot",
                        "rival_sha256",
                        "origin_match_id",
                        "p1_spec",
                        "p2_spec",
                        "applied_p1_upgrade_ids",
                        "applied_p2_upgrade_ids",
                    )
                ),
            ]
            for name in ARMS
        ]
        if any(fixture != fixtures[0] for fixture in fixtures[1:]):
            fixture_conflicts.append(key_text(key))
            continue
        groups[next(iter(races))].append(key)
        labels = {defender_roster(arms[name][key]["row"]) for name in ARMS}
        roster = labels.pop() if len(labels) == 1 else "inconsistent"
        rosters[roster].append(key)

    def group(keys):
        combat = [
            key
            for key in keys
            if all(
                arms[name][key]["outcome"].get("army_exchange") is not None
                for name in ARMS
            )
        ]
        accepted = [
            key
            for key in keys
            if all(arms[name][key]["receipts"] is not None for name in ARMS)
        ]
        pairs = {
            f"{left}_vs_{right}": sum(
                matched([arms[left][key], arms[right][key]]) for key in keys
            )
            for left, right in combinations(ARMS, 2)
        }
        return {
            "common_valid_scenarios": [key_text(key) for key in keys],
            "common_combat_scenarios": [key_text(key) for key in combat],
            "army_exchange_totals": {
                name: {
                    metric: sum(
                        arms[name][key]["outcome"]["army_exchange"][metric]
                        for key in combat
                    )
                    for metric in ("score", "at_5s", "at_10s", "at_end")
                }
                for name in ARMS
            }
            if combat
            else None,
            "common_receipt_scenarios": [key_text(key) for key in accepted],
            "matched_recorded_setups": {
                **pairs,
                "all_three": sum(
                    matched([arms[name][key] for name in ARMS]) for key in keys
                ),
            },
            "outcomes": {
                name: outcomes([arms[name][key] for key in keys]) for name in ARMS
            },
            "accepted_command_distribution": {
                name: distribution([arms[name][key] for key in accepted])
                for name in ARMS
            },
        }

    def roster_comparison(keys):
        report = group(keys)
        return {
            "common_valid_scenarios": report["common_valid_scenarios"],
            "matched_recorded_setups": report["matched_recorded_setups"],
            "common_combat_scenarios": report["common_combat_scenarios"],
            "army_exchange_totals": report["army_exchange_totals"],
            "totals": {
                name: {
                    "economy_passes": int(data["totals"]["economy_passes"]),
                    "worker_losses": data["totals"]["worker_losses"],
                    "minerals_gathered": data["totals"]["minerals_gathered"],
                    "hall_outcomes": {
                        site: line["hall_outcomes"]
                        for site, line in data["lines"].items()
                    },
                    "credited_trade": data["totals"]["credited_trade"],
                }
                for name, data in report["outcomes"].items()
            },
        }

    return {
        "overall": group(sorted(key for keys in groups.values() for key in keys)),
        "by_race": {race: group(keys) for race, keys in groups.items()},
        "by_defender_roster": {
            label: roster_comparison(keys) for label, keys in sorted(rosters.items())
        },
        "invalid": {
            name: {key_text(key): issue for key, issue in invalid[name].items()}
            for name in ARMS
        },
        "missing": missing,
        "receipt_errors": receipt_errors,
        "inconsistent_races": conflicts,
        "inconsistent_fixtures": fixture_conflicts,
        "notes": [
            "Army exchange counts enemy-credited nonworker unit losses at estimated replacement cost. Positive favors the defender. Score averages the running advantage over ten seconds from release. Snapshots are cumulative.",
            "Outcomes use the same valid scenario and seed in all three arms. Exact recorded setup matches are counted separately.",
            "Each scenario and seed counts once by friendly guard types present at release across both bases. Mixed groups share one result. Workers and structures are excluded from the roster.",
            "Receipt distributions use only scenarios with a verified capture in every arm. Each command with eligible recipients contributes total weight one.",
            "Direct unit targets, point attacks and directional moves use the eligibility rules in micro_receipts. The distribution excludes orders outside those rules.",
            "Credited trade subtracts friendly enemy-credited replacement cost from foe cost. The all-friendly-worker adjustment charges 50 for each additional reported worker loss.",
            "These comparisons are descriptive. Setup filtering and observed order receipts cannot establish a policy effect.",
        ],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arm in ARMS:
        parser.add_argument(arm, type=Path)
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    arms, invalid, receipt_errors = {}, {}, {}
    for name in ARMS:
        arms[name], invalid[name], receipt_errors[name] = read_arm(getattr(args, name))
    report = summarize(arms, invalid, receipt_errors)
    report["folders"] = {name: str(getattr(args, name)) for name in ARMS}
    output = json.dumps(report, indent=2) + "\n"
    if args.out:
        args.out.write_text(output)
    else:
        print(output, end="")


if __name__ == "__main__":
    main()
