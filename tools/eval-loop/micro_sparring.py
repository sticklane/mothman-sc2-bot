"""Mine simultaneous contacts from one pro replay split for two working mineral lines."""

import argparse
import json
from collections import defaultdict
from pathlib import Path
from statistics import mean

from loss_sources import UNITS
from play_review import FPS

# Mobile ground units the drill can place without hidden modes or setup energy.
FORCES = {
    "Protoss": ("Zealot", "Stalker", "Adept", "Immortal", "Colossus", "Archon"),
    "Terran": ("Marine", "Marauder", "Reaper", "Hellion", "Cyclone", "SiegeTank"),
    "Zerg": ("Roach", "Hydralisk", "Zergling", "Ravager", "Baneling", "Queen"),
}
RACE = {name[0]: name for name in FORCES}
WORKER = {"P": "probe", "T": "scv", "Z": "drone"}


def force(names, race, defending):
    # Use up to two observed kinds, scaling each side to a comparable budget.
    selected = [k for k in FORCES[RACE[race]] if k in names]
    selected = sorted(selected, key=UNITS.get)[:2]
    if not selected:
        return []
    budget = 500 / len(selected)
    return [
        [
            ("siege-tank" if k == "SiegeTank" else k.lower()),
            max(1, min(12, round(budget / UNITS[k]))),
            3 + i if defending else 7 + i,
            (-1 if i == 0 else 1) * (2 if defending else 1),
        ]
        for i, k in enumerate(selected)
    ]


def composition(armies, site=None):
    """Distinguish the two sides and both fronts when comparing drill rosters."""
    return {
        (i, row[0])
        for i, army in enumerate(armies)
        if site is None or site == ("main" if i < 2 else "natural")
        for row in army
        if row[0] not in WORKER.values()
    }


def priorities(rounds, splits, *, local_only=False):
    """Revisit costly decisions in each matchup on new replay origins."""
    previous = {}
    gaps = defaultdict(list)
    for cases, report in rounds:
        for case in cases["scenarios"]:
            if splits.get(case["origin_match_id"]) != "train":
                raise ValueError("prior practice must contain training replays only")
            previous[case["id"]] = case
        for pair in report["pairs"]:
            if "skip" in pair:
                continue
            case = previous.get(pair["case"])
            if not case or pair["origin"] != case["origin_match_id"]:
                raise ValueError("unrecognized feedback origin")
            if "worker_front" in pair:
                # Either transfer policy can be worse. Practice the source
                # line again, measuring the cost across both bases.
                site = pair["worker_front"]
                if site not in ("main", "natural") or pair.get("preference") not in (
                    "original",
                    "earlier",
                ):
                    raise ValueError("invalid worker preference")
                baseline, candidate = pair["scores"]
                gaps[pair["case"], site].append(abs(candidate - baseline))
            elif pair.get("credited_fronts"):
                baseline, candidate = pair["line_rewards"]
                for site in pair["credited_fronts"]:
                    gaps[pair["case"], site].append(
                        baseline[site]["score"] - candidate[site]["score"]
                    )
            elif not local_only:
                baseline, candidate = pair["scores"]
                gaps[pair["case"], None].append(baseline - candidate)
    goals = {}
    for (name, site), values in gaps.items():
        case = previous[name]
        mu = case["our_race"][0] + "v" + case["enemy_race"][0]
        shortfall = mean(values)
        if shortfall <= goals.get(mu, (0,))[0]:
            continue
        armies = [
            case[k]
            for k in ("p1_units", "p2_units", "p1_natural_units", "p2_natural_units")
        ]
        goals[mu] = (shortfall, name, composition(armies, site), site)
    return {v["origin_match_id"] for v in previous.values()}, goals


def target_front(forces, ranged, site=None):
    """A ranged defender and two enemy kinds must be on the same front."""
    return any(
        (site is None or site == name)
        and any(row[0].replace("-", "") in ranged for row in defenders)
        and len({row[0] for row in enemies}) > 1
        for name, defenders, enemies in (
            ("main", *forces[:2]),
            ("natural", *forces[2:]),
        )
    )


def decision_contexts(rounds):
    """Which defenders and threats actually changed a credited decision together?"""
    contexts = defaultdict(set)
    for _, report in rounds:
        for pair in report["pairs"]:
            if "skip" in pair:
                continue
            for switch in pair.get("switches", ()):
                site = switch["front"]
                if site in pair.get("credited_fronts", ()):
                    contexts[pair["case"], site].add(
                        (switch["actor"], switch["nearest"])
                    )
    return contexts


def repeats_contact(forces, site, contexts):
    if not contexts or site not in ("main", "natural"):
        return False
    from micro_imitation import vocabulary

    ids = vocabulary()
    defenders, enemies = forces[:2] if site == "main" else forces[2:]
    return any(
        (ids.get(a[0].replace("-", "")), ids.get(b[0].replace("-", ""))) in contexts
        for a in defenders
        for b in enemies
    )


def fixtures(
    players,
    splits,
    per_matchup=2,
    *,
    fold="train",
    rounds=(),
    ranged=None,
    local_only=False,
):
    if fold not in ("train", "test") or per_matchup < 1:
        raise ValueError("require a positive number of cases and a pro replay split")
    prefix = "practice" if fold == "train" else "exam"
    if fold != "train" and (rounds or ranged is not None):
        raise ValueError("feedback must never select test cases")
    seen, goals = priorities(rounds, splits, local_only=local_only)
    contexts = decision_contexts(rounds)
    options = defaultdict(list)
    for p in players:
        if p["cohort"] != "pro" or splits.get(p["sha"]) != fold:
            continue
        mu = p["match"]
        for a in p["rows"]:
            if a[1] != "Home expansion" or not a[10]:
                continue
            for b in p["rows"]:
                if (
                    abs(a[0] - b[0]) > 12 * FPS
                    or (a[11] - b[11]) ** 2 + (a[12] - b[12]) ** 2 < 25**2
                ):
                    continue
                forces = [
                    force(r[i], mu[0 if i == 6 else 2], i == 6)
                    for r in (b, a)
                    for i in (6, 7)
                ]
                if not all(forces):
                    continue
                if ranged is not None and not target_front(
                    forces, ranged, goals[mu][3] if mu in goals else None
                ):
                    continue
                rank = (-min(a[5], b[5]), abs(a[0] - b[0]), p["sha"], a[0], b[0])
                if mu in goals:
                    _, prior, target, site = goals[mu]
                    candidate = composition(forces, site)
                    overlap = len(target & candidate) / max(1, len(target | candidate))
                    repeat = repeats_contact(forces, site, contexts[prior, site])
                    rank = (not repeat, -overlap, *rank)
                options[mu].append((rank, p, a, b, forces))
    used = {
        row["origin_match_id"]
        for row in json.loads(
            Path(__file__).with_name("expansion_contacts.json").read_bytes()
        )["scenarios"]
    }
    used.update(seen)
    for mu, choices in sorted(options.items()):
        count = 0
        for rank, p, a, b, (main, raid, natural, push) in sorted(
            choices, key=lambda x: x[0]
        ):
            if p["sha"] in used:
                continue
            used.add(p["sha"])
            workers = [[WORKER[mu[0]], 14, -3, 0]]
            yield {
                "id": f"{prefix}-{mu.lower()}-{p['sha'][:10]}",
                "our_race": RACE[mu[0]],
                "enemy_race": RACE[mu[2]],
                "description": f"Two mining lines under simultaneous pressure. Contact types from {p['map']} loops {a[0]} and {b[0]}. Forces scaled for practice.",
                "origin_match_id": p["sha"],
                "source": "replay-review",
                "tier": "econ-harass",
                "category": "runby-defense",
                "terrain": "mineral-line-harass",
                "scoring_mode": "mineral-defense",
                "use_main_base": True,
                "max_loops": 960,
                "pass_net_econ_min": 1080,
                "two_base_setup_loop": 360,
                "p1_units": workers + main,
                "p1_natural_units": workers + natural,
                "p2_units": raid,
                "p2_natural_units": push,
                "evidence": {
                    **(
                        {
                            "practice_gap": goals[mu][0],
                            "prior_case": goals[mu][1],
                            "prior_front": goals[mu][3],
                            "roster_overlap": -rank[1],
                            "repeated_contact_types": not rank[0],
                        }
                        if mu in goals
                        else {}
                    ),
                    "side": p["side"],
                    "expansion_loop": a[0],
                    "other_loop": b[0],
                    "patch": p["patch"],
                },
            }
            count += 1
            if count == per_matchup:
                break


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("battles", type=Path)
    cli.add_argument("splits", type=Path)
    cli.add_argument("output", type=Path)
    cli.add_argument(
        "--local-only",
        action="store_true",
        help="Use credited base decisions and worker comparisons for practice priorities",
    )
    cli.add_argument("--per-matchup", type=int, default=2)
    cli.add_argument("--fold", choices=("train", "test"), default="train")
    cli.add_argument(
        "--round",
        action="append",
        type=Path,
        nargs=2,
        metavar=("CASES", "FEEDBACK"),
        default=[],
    )
    cli.add_argument(
        "--targets",
        type=Path,
        metavar="DATA_PB",
        help="require ranged defenders and mixed enemy types on the practice front",
    )
    args = cli.parse_args()
    ranged = None
    if args.targets:
        from micro_imitation import vocabulary
        from target_samples import weapons

        catalog = weapons(args.targets)
        ranged = {
            name
            for name, kind in vocabulary().items()
            if catalog.get(kind, (0, 0))[0] > 1
        }
    rows = list(
        fixtures(
            json.loads(args.battles.read_bytes()),
            json.loads(args.splits.read_bytes()),
            args.per_matchup,
            fold=args.fold,
            ranged=ranged,
            local_only=args.local_only,
            rounds=[
                (json.loads(cases.read_bytes()), json.loads(report.read_bytes()))
                for cases, report in args.round
            ],
        )
    )
    if args.targets and rows:
        counts = {a + "v" + b: 0 for a in RACE for b in RACE}
        for row in rows:
            counts[row["our_race"][0] + "v" + row["enemy_race"][0]] += 1
        print("Mixed-target practice by matchup", counts)
    elif len(rows) != 9 * args.per_matchup:
        raise ValueError("Not enough qualifying contacts")
    args.output.write_text(
        json.dumps({"schema_version": 3, "scenarios": rows}, indent=1)
    )
