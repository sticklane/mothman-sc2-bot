"""Audit matched professional and historical Rust orders across the combat roster."""

import argparse
import gzip
import json
import math
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from pathlib import Path

from micro_imitation import ACTIONS, NONCOMBAT, RADIUS, vocabulary
from mix_drills import arena_module

RACES = {"T": "Terran", "P": "Protoss", "Z": "Zerg"}
MATCHUPS = tuple(f"{own}v{enemy}" for own in RACES for enemy in RACES)
BANDS = ("0 to under 4", "4 to under 8", "8 to 12")
MIN_GAMES = 2
MIN_VOTES = 3
THIN_GAMES = 8
THIN_VOTES = 40
THIN_COVERAGE = 0.2


@dataclass
class Support:
    rows: int = 0
    games: set = field(default_factory=set)
    commands: set = field(default_factory=set)
    votes: Counter = field(default_factory=Counter)

    def add(self, row):
        self.rows += 1
        self.games.add(row[0])
        self.commands.add((row[0], row[4], row[5]))
        self.votes[ACTIONS[row[10]]] += row[11]

    def merge(self, other):
        self.rows += other.rows
        self.games.update(other.games)
        self.commands.update(other.commands)
        self.votes.update(other.votes)

    @property
    def weight(self):
        return math.fsum(self.votes.values())

    def enough(self):
        return len(self.games) >= MIN_GAMES and self.weight >= MIN_VOTES - 1e-9

    def shares(self):
        weight = self.weight
        return (
            {action: self.votes[action] / weight for action in ACTIONS}
            if weight
            else None
        )

    def record(self):
        return {
            "rows": self.rows,
            "games": len(self.games),
            "commands": len(self.commands),
            "votes": self.weight,
            "shares": self.shares(),
        }


def read_rows(paths, split, roster):
    for path in paths:
        with gzip.open(path, "rt") as src:
            for line in src:
                row = json.loads(line)
                if row[2] not in MATCHUPS:
                    raise ValueError(f"Unknown matchup {row[2]} in {path}")
                roster[row[2][0]].add(row[6])
                if row[1] == split:
                    yield row


def collect(rows):
    cells = defaultdict(Support)
    command_weights = Counter()
    for row in rows:
        sha, _, matchup, _, side, order, actor, nearest, _, geometry, action, weight = (
            row
        )
        distance = geometry[0] * RADIUS
        if (
            matchup not in MATCHUPS
            or side not in (1, 2)
            or not math.isfinite(distance)
            or not 0 <= distance <= RADIUS
            or type(action) is not int
            or not 0 <= action < len(ACTIONS)
            or not math.isfinite(weight)
            or not 0 < weight <= 1
        ):
            raise ValueError(f"Invalid contact row in {sha}, order {order}")
        command_weights[sha, side, order] += weight
        band = 0 if distance < 4 else 1 if distance < 8 else 2
        cells[matchup, actor, nearest, band].add(row)
    if any(weight > 1 + 1e-9 for weight in command_weights.values()):
        raise ValueError(
            "Contact rows exceed one vote per command, check repeated inputs"
        )
    return cells


def total(cells):
    out = Support()
    for cell in cells:
        out.merge(cell)
    return out


def status(pro, rust):
    if not pro.rows:
        return "no_pro"
    if not rust.rows:
        return "no_rust"
    if not pro.enough():
        return "pro_below_match_threshold"
    if not rust.enough():
        return "matched_low_rust_support"
    return "matched"


def comparison(keys, pro, rust):
    empty = Support()
    full_pro = total(pro[k] for k in keys if k in pro)
    full_rust = total(rust[k] for k in keys if k in rust)
    paired = [k for k in keys if k in pro and k in rust and pro[k].enough()]
    matched_pro = total(pro[k] for k in paired)
    matched_rust = total(rust[k] for k in paired)
    coverage = matched_rust.weight / full_rust.weight if full_rust.weight else None
    pro_expected = Counter()
    for key in paired:
        for action, share in pro[key].shares().items():
            pro_expected[action] += share * rust[key].weight
    expected = (
        {a: pro_expected[a] / matched_rust.weight for a in ACTIONS} if paired else None
    )
    actual = matched_rust.shares()
    gap = {a: 100 * (actual[a] - expected[a]) for a in ACTIONS} if paired else None
    flags = Counter(status(pro.get(k, empty), rust.get(k, empty)) for k in keys)
    if not full_pro.rows:
        flags["no_pro_rows"] += 1
    if not full_rust.rows:
        flags["no_rust_rows"] += 1
    if not paired:
        flags["no_matched_contexts"] += 1
    elif (
        len(matched_rust.games) < THIN_GAMES
        or matched_rust.weight < THIN_VOTES
        or coverage < THIN_COVERAGE
    ):
        flags["thin_matched_coverage"] += 1
    return {
        "raw_pro": full_pro.record(),
        "raw_rust": full_rust.record(),
        "matched_pro_support": matched_pro.record(),
        "matched_rust": matched_rust.record(),
        "pro_reweighted_shares": expected,
        "gap_pp": gap,
        "total_variation": sum(abs(v) for v in gap.values()) / 200 if gap else None,
        "rust_vote_coverage": coverage,
        "context_count": len(keys),
        "matched_contexts": len(paired),
        "flags": dict(sorted(flags.items())),
    }


def audit(pro_rows, rust_rows, names, eligible, excluded, roster=None):
    pro, rust = collect(pro_rows), collect(rust_rows)
    if not pro or not rust:
        raise ValueError("Both cohorts must contain contact rows")
    if total(pro.values()).games & total(rust.values()).games:
        raise ValueError("Professional and Rust cohorts share a replay")
    by_actor, by_match, by_race = (
        defaultdict(list),
        defaultdict(list),
        defaultdict(list),
    )
    for key in sorted(pro.keys() | rust.keys()):
        matchup, actor, _, _ = key
        by_actor[matchup, actor].append(key)
        by_match[matchup].append(key)
        by_race[matchup[0]].append(key)
    observed = {key[1] for key in by_actor}

    def name(kind):
        return names.get(kind, f"Unit {kind}")

    reports = {}
    for race, label in RACES.items():
        actors = {key[1] for key in by_race[race]}
        if roster is not None:
            actors.update(roster[race])
        matchups = {}
        for matchup in (mu for mu in MATCHUPS if mu[0] == race):
            breakdown = {}
            for actor in sorted(actors):
                keys = by_actor[matchup, actor]
                out = comparison(keys, pro, rust)
                out["contexts"] = [
                    {
                        "nearest_enemy_id": foe,
                        "nearest_enemy": name(foe),
                        "distance_band": BANDS[band],
                        "status": status(
                            pro.get(key, Support()), rust.get(key, Support())
                        ),
                        "pro": pro.get(key, Support()).record(),
                        "rust": rust.get(key, Support()).record(),
                    }
                    for key in keys
                    for _, _, foe, band in (key,)
                ]
                out["name"] = name(actor)
                breakdown[str(actor)] = out
            matchups[matchup] = comparison(by_match[matchup], pro, rust) | {
                "actors": breakdown,
            }
        reports[race] = comparison(by_race[race], pro, rust) | {
            "name": label,
            "matchups": matchups,
        }
    return {
        "actions": list(ACTIONS),
        "distance_bands": list(BANDS),
        "pro_match_floor": {"games": MIN_GAMES, "votes": MIN_VOTES},
        "thin_actor_cutoffs": {
            "rust_games": THIN_GAMES,
            "rust_votes": THIN_VOTES,
            "rust_vote_coverage": THIN_COVERAGE,
        },
        "pro": total(pro.values()).record(),
        "rust": total(rust.values()).record(),
        "races": reports,
        "unobserved_eligible": {str(k): name(k) for k in sorted(eligible - observed)},
        "excluded_from_labeling": {str(k): name(k) for k in sorted(excluded)},
    }


def percent(value):
    return "n/a" if value is None else f"{100 * value:.1f}%"


def record(summary):
    return f"{summary['games']} / {summary['rows']:,} / {summary['votes']:,.1f}"


def shares(values):
    return " / ".join(percent(values[a]) for a in ACTIONS) if values else "n/a"


def markdown(result):
    out = [
        "# Combat roster audit",
        "",
        f"Professional fold **{result['pro_split']}** compared with historical Rust ladder contacts.",
        "",
        (
            "Every actor observed in the input files appears under each matchup of its observed race, even if absent in this fold. "
            "The JSON inventories every observed context and its support. A matchup or actor with no rows is an explicit gap. "
            "Eligible actor types absent across both cohorts and contact-label exclusions are listed below."
        ),
        "",
        (
            "Actions appear in this order **target / point attack / close / back / side / hold / Blink**. "
            "Support columns give games / actor rows / order votes. One order contributes one vote divided across its "
            "labeled actors, and fractional votes stay fractional after filtering."
        ),
        "",
        (
            "Matching uses ordered matchup, actor type, nearest sampled enemy type and distance at 0 to under 4, "
            "4 to under 8, and 8 to 12 map units. A cell needs at least two pro games and three pro votes. "
            "The matched pro mix is reweighted to the Rust votes in the same cells. "
            "The thin flag indicates fewer than eight matched Rust games, fewer than 40 matched Rust votes "
            "or lower than 20% Rust vote coverage. Thin rows are retained."
        ),
        "",
        "| Race | Raw Rust | Matched Rust | Matched pro support | Rust coverage | Rust action mix | Matched pro action mix |",
        "| --- | ---: | ---: | ---: | ---: | --- | --- |",
    ]
    for race in result["races"].values():
        out.append(
            f"| {race['name']} | {record(race['raw_rust'])} | {record(race['matched_rust'])} | "
            f"{record(race['matched_pro_support'])} | {percent(race['rust_vote_coverage'])} | "
            f"{shares(race['matched_rust']['shares'])} | {shares(race['pro_reweighted_shares'])} |"
        )
    for race in result["races"].values():
        out.extend(["", f"## {race['name']}", ""])
        for matchup, part in race["matchups"].items():
            out.extend(
                [
                    f"### {matchup}",
                    "",
                    (
                        f"Rust coverage **{percent(part['rust_vote_coverage'])}**. "
                        f"Raw Rust {record(part['raw_rust'])}. Matched Rust {record(part['matched_rust'])}. "
                        f"Matched pro support {record(part['matched_pro_support'])}."
                    ),
                    "",
                    f"Matched Rust action mix {shares(part['matched_rust']['shares'])}.",
                    "",
                    f"Matched pro action mix {shares(part['pro_reweighted_shares'])}.",
                    "",
                    "| Actor | Raw pro | Raw Rust | Matched pro support | Matched Rust | Rust coverage | Rust action mix | Matched pro action mix | Flags |",
                    "| --- | ---: | ---: | ---: | ---: | ---: | --- | --- | --- |",
                ]
            )
            for actor in part["actors"].values():
                flags = ", ".join(
                    f"{k.replace('_', ' ')} ({v})"
                    for k, v in actor["flags"].items()
                    if k != "matched"
                )
                out.append(
                    f"| {actor['name']} | {record(actor['raw_pro'])} | {record(actor['raw_rust'])} | "
                    f"{record(actor['matched_pro_support'])} | {record(actor['matched_rust'])} | "
                    f"{percent(actor['rust_vote_coverage'])} | {shares(actor['matched_rust']['shares'])} | "
                    f"{shares(actor['pro_reweighted_shares'])} | {flags or 'n/a'} |"
                )
            out.append("")
    out.extend(
        [
            "## Coverage limitations",
            "",
            "Unobserved eligible types in these inputs include "
            + (", ".join(result["unobserved_eligible"].values()) or "none")
            + ".",
            "",
            "The extractor excludes these vocabulary types from actor labeling "
            + ", ".join(result["excluded_from_labeling"].values())
            + ".",
            "",
            (
                "The denominator contains extracted orders, so it omits passive frames, automatic acquisition without an order, "
                "and unlabeled spells. Point attack gives an order destination and direct target gives a selected unit. "
                "These labels do not establish actual firing, damage, command acceptance, vision, or effects of a changed policy. "
                "Sparse tracker snapshots, up to 36 loops before an order, also omit contact geometry. "
                "Within one match cell, support geometry, health, cooldown, prior action, tech, and terrain can differ. "
                "Historical Rust and professional inputs use different patches and possibly different extraction and decision cadences. "
                "Repeated commands from one replay are dependent. Large gaps describe these cohorts and do not establish optimal policy."
            ),
            "",
        ]
    )
    return "\n".join(out)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--pro", type=Path, nargs="+", required=True)
    parser.add_argument("--rust", type=Path, nargs="+", required=True)
    parser.add_argument(
        "--pro-split", choices=("train", "validation", "test"), default="test"
    )
    args = parser.parse_args()
    vocab = set(vocabulary().values())
    names = {
        kind: name.replace("-", " ").title()
        for kind, name in arena_module().CANONICAL_UNIT_NAMES.items()
    }
    roster = defaultdict(set)
    result = audit(
        read_rows(args.pro, args.pro_split, roster),
        read_rows(args.rust, "ladder", roster),
        names,
        vocab - NONCOMBAT,
        vocab & NONCOMBAT,
        roster,
    )
    result["pro_split"] = args.pro_split
    result["sources"] = {
        "pro": [str(p.resolve()) for p in args.pro],
        "rust": [str(p.resolve()) for p in args.rust],
    }
    args.out.mkdir(parents=True, exist_ok=True)
    (args.out / "roster.json").write_text(
        json.dumps(result, indent=2, allow_nan=False) + "\n"
    )
    (args.out / "roster.md").write_text(markdown(result))


if __name__ == "__main__":
    main()
