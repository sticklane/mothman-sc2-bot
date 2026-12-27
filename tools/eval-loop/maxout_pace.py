"""Compare simultaneous completed rosters against individual pro replay sides."""

import argparse
import csv
import json
from collections import Counter, defaultdict
from pathlib import Path
from statistics import median

from layout_drills import compare_sites
from maxout_production import report as production_report
from maxout_roster import category
from maxout_targets import load_pro, load_quiet
from play_review import FPS

GROUPS = ("workers", "bases", "production", "units", "infrastructure")
# A higher tier can fill a lower-tier requirement once. A player with one
# Hive does not meet the goal of having both a Hatchery and a Lair.
UPGRADES = {
    "Lair": ("Hive",),
    "Hatchery": ("Lair", "Hive"),
    "CommandCenter": ("OrbitalCommand", "PlanetaryFortress"),
    "Gateway": ("WarpGate",),
    "Spire": ("GreaterSpire",),
}


def missing(need, have):
    """Unmet counts at one instant. Never exchange different army units."""
    short = need - have
    if short.keys() & UPGRADES.keys():
        spare = have - need
        for kind, alternatives in UPGRADES.items():
            for upgrade in alternatives:
                take = min(spare[upgrade], short[kind])
                if take:
                    short[kind] -= take
                    spare[upgrade] -= take
        return +short
    return short


def snapshot(frames, tick):
    return next((roster for t, roster in reversed(frames) if t <= tick), Counter())


def compare(frames, end, target, tick):
    """Keep the joint clock independent from each group's first completion."""
    if not target or end < tick:
        raise ValueError("need a target and local coverage at its deadline")
    groups = {k: category(k) for k in target}
    active = set(groups.values())
    if not active <= set(GROUPS):
        raise ValueError(f"unclassified target {active - set(GROUPS)}")
    first = {}
    core = joint = None
    never = target.copy()
    for when, have in frames:
        if when > end:
            break
        short = missing(target, have)
        never &= short
        for group in active - {groups[k] for k in short}:
            first.setdefault(group, when)
        if core is None and all(groups[k] == "infrastructure" for k in short):
            core = when
        if not short:
            joint = when
            break
    return {
        "required": dict(target),
        "missing_at_deadline": dict(missing(target, snapshot(frames, tick))),
        "never_filled": dict(never),
        "first_by_group": first,
        "core": core,
        "joint": joint,
    }


def lead(pro, bot, key):
    when = bot[key]
    return None if when is None else round((pro[key] - when) / FPS, 2)


def score(quiet, references, minutes=(2, 3, 4, 5)):
    by_match = defaultdict(list)
    for ref in references:
        by_match[ref["matchup"]].append(ref)
    for bot in quiet:
        for ref in by_match[bot["matchup"]]:
            for minute in minutes:
                tick = round(minute * 60 * FPS)
                if min(bot["end"], ref["end"]) < tick:
                    raise ValueError("a game ended before the requested checkpoint")
                loss = ref["first_loss"]
                target = snapshot(ref["frames"], tick)
                pro = compare(ref["frames"], tick, target, tick)
                bot_times = compare(bot["frames"], bot["end"], target, tick)

                yield {
                    "id": bot["id"],
                    "matchup": bot["matchup"],
                    "map": bot["map"],
                    "seed": bot["seed"],
                    "book": bot["book"],
                    "local_sha": bot["sha"],
                    "local_side": bot["side"],
                    "local_build": bot["build"],
                    "local_end": bot["end"],
                    "local_prefix": bot["context"]["prefix"],
                    "pro_map": ref["map"],
                    "pro_sha": ref["sha"],
                    "pro_side": ref["side"],
                    "pro_build": ref["build"],
                    "year": ref["year"],
                    "cohort": ref["cohort"],
                    "first_loss": loss,
                    "before_loss": loss is None or loss > tick,
                    "minute": minute,
                    "deadline": tick,
                    "pro_core": pro["core"],
                    "pro_joint": pro["joint"],
                    "pro_first_by_group": pro["first_by_group"],
                    "core_lead_seconds": lead(pro, bot_times, "core"),
                    "lead_seconds": lead(pro, bot_times, "joint"),
                    **bot_times,
                }


def core_result(row):
    """Separate a late joint roster from missing counts and disjoint peaks."""
    if row["core"] is not None:
        return "on time" if row["core"] <= row["pro_core"] else "late"
    if any(category(k) != "infrastructure" for k in row["never_filled"]):
        return "count missing"
    return "different times"


def summarize(rows, lead):
    core = [r for r in rows if r["core"] is not None]
    joint = [r for r in rows if r["joint"] is not None]
    gaps = Counter(k for r in rows for k in r["missing_at_deadline"])
    return {
        "targets": len(rows),
        "sides": len({(r["pro_sha"], r["pro_side"]) for r in rows}),
        "core_achieved": len(core),
        "core_on_time": sum(r["core"] <= r["pro_core"] for r in core),
        "core_ahead": sum(
            r["pro_core"] > 0 and r["core"] * 100 <= r["pro_core"] * (100 - lead)
            for r in core
        ),
        "achieved": len(joint),
        "on_time": sum(r["joint"] <= r["pro_joint"] for r in joint),
        "ahead": sum(
            r["pro_joint"] > 0 and r["joint"] * 100 <= r["pro_joint"] * (100 - lead)
            for r in joint
        ),
        "lead_seconds_if_reached": median(r["lead_seconds"] for r in joint)
        if joint
        else None,
        "on_time_by_group": {
            k: [
                sum(
                    r["first_by_group"].get(k, float("inf"))
                    <= r["pro_first_by_group"][k]
                    for r in eligible
                ),
                len(eligible),
            ]
            for k in GROUPS
            if (
                eligible := [
                    r for r in rows if any(category(u) == k for u in r["required"])
                ]
            )
        },
        "common_gaps": gaps.most_common(5),
    }


def economy(quiet, refs):
    """Compare worker cohorts and expansion attempts on the original pro clocks."""
    lines = [
        "# Worker output and expansion attempts",
        "",
        "Each row compares one drill to individual professional sides in the same matchup. Prefix misses are context only. The pro sides are repeated for pinned Random. Counts use completions including workers later lost or consumed. A start is a town hall foundation, which can be cancelled, rebuilt or used for extra production. Times are in game seconds.",
        "",
        "| Drill | Prefix | New workers at 2 / 3 / 4 / 5 min | Sampled hall idle s | Below target with funds s | Open basic army slot s |",
        "|---|---|---|---:|---:|---:|",
    ]
    for q in quiet:
        c = q["context"]
        idle = c["worker_idle"].get("5m", {})

        def seconds(key, idle=idle):
            return f"{idle[key] / FPS:.1f}" if key in idle else "n/a"

        workers = " / ".join(str(c["windows"][f"{i}m"]["workers"]) for i in range(2, 6))
        lines.append(
            f"| {q['id']} | {c['prefix']} | {workers} | {seconds('idle_hall_loops')} | {seconds('gross_funded_below_target_idle_hall_loops')} | {c['open_basic_slot_seconds'] if c['open_basic_slot_seconds'] is not None else 'n/a'} |"
        )
    lines += [
        "",
        "Idle hall time adds across completed bases. Funds are gross before reservations. Open basic army slots are sampled before same-step purchases and cover only the current basic unit. They can be waiting for resources or another goal. Larva are shared, so these queue measures are omitted for Zerg. The [production breakdown](production.html) gives comparable replay delivery delays and completed slot exposure.",
        "",
        "| Drill | Milestone through 5 min | Bot time | Bot workers at foundation | Pro reached / sides | Pro before first known loss | Bot no later / those |",
        "|---|---|---:|---:|---:|---:|---:|",
    ]

    def milestones(row):
        c = row["context"]
        for index, tick in enumerate(c["worker_births"], 1):
            if index % 5 == 0:
                yield f"Worker delivery {index}", tick, None
        for index, h in enumerate(c["hall_starts"], 1):
            yield (
                f"Hall start {index}",
                h["tick"],
                sum(n for k, n in h["completed"].items() if category(k) == "workers"),
            )

    def goals(row):
        return {k: (t, n) for k, t, n in milestones(row)}

    for q in quiet:
        matches = [r for r in refs if r["matchup"] == q["matchup"]]
        bot = goals(q)
        clocks = defaultdict(list)
        for ref in matches:
            for name, t, _ in milestones(ref):
                clocks[name].append(
                    (t, ref["first_loss"] is None or ref["first_loss"] > t)
                )
        for key in dict.fromkeys([*bot, *clocks]):
            tick, staff = bot.get(key, (None, None))
            eligible = [t for t, ok in clocks[key] if ok]
            earlier = sum(tick is not None and tick <= t for t in eligible)
            time = f"{tick / FPS:.1f}" if tick is not None else "unreached"
            pace = f"{earlier}/{len(eligible)}" if eligible else "n/a"
            lines.append(
                f"| {q['id']} | {key} | {time} | {staff if staff is not None else ''} | {len(clocks[key])}/{len(matches)} | {len(eligible)} | {pace} |"
            )
    return "\n".join(lines) + "\n"


def deadlines(rows):
    """Require both fixed and pinned Random to reproduce each distinct pro side."""
    paired = defaultdict(dict)
    for r in rows:
        if r["minute"] == 5 and r["local_prefix"]:
            key = r["pro_sha"], r["pro_side"]
            profile = r["id"].startswith("X-")
            if profile in paired[key]:
                raise ValueError("duplicate profile for a five-minute pro side")
            paired[key][profile] = r
    for label, minute in [("Pro time", None), ("5:00", 5), ("6:00", 6), ("7:00", 7)]:
        passed = total = 0
        for pair in paired.values():
            if len(pair) < 2:
                continue
            limit = round(minute * 60 * FPS) if minute else pair[False]["pro_core"]
            if any(r["local_end"] < limit for r in pair.values()):
                continue
            total += 1
            passed += all(
                r["core"] is not None and r["core"] <= limit for r in pair.values()
            )
        yield label, passed, total


def render(quiet, rows, lead, split):
    lines = [
        "# Can the bot field the same roster earlier?",
        "",
        f"Professional {split} sides are grouped by matchup and opening. A prefix miss is a different build, useful for diagnosing a plan mismatch only. Multiple local runs reuse the same pro targets. Counts below are comparisons, not independent trials.",
        "",
        "At each minute we take one pro's completed units, production buildings, bases and workers. All four groups must coexist in the bot replay. Extra assets are allowed. Full also requires other structures. Only explicitly listed higher building tiers can substitute. A match can happen after the deadline. We stop at the last observed loop, including when the bot maxes with units queued.",
        "",
        f"Ahead means using at least {lead:g}% less game time than the pro first needed to field the same core roster. This is a configurable goal. It does not measure statistical significance. Both clocks start at game start. Gaps are counted at the sample minute. Maps, patch versions and pressure can differ. No recorded kill does not exclude scouting or harassment.",
        "",
        "[Workers, idle time and expansion attempts](economy.md) · [Production](production.html) · [Rosters and gaps](targets.csv) · [Replay paths, builds, worker births and town hall starts](context.json)",
    ]
    paired = list(deadlines(rows))
    if any(total for _, _, total in paired):
        lines += [
            "",
            "## When did both profiles reach the five-minute core?",
            "",
            "Each pro side counts once. Both the fixed race and pinned Random must match the opening and cover the deadline. Pro time is when that player first fielded the core. Later columns in the matchup tables can include much longer drills.",
            "",
            "| Deadline | Matched by both | Eligible pro sides |",
            "| --- | ---: | ---: |",
            *(f"| {label} | {passed} | {total} |" for label, passed, total in paired),
        ]
    lines += [
        "",
        "## What prevented a five-minute match?",
        "",
        "Only matching opening prefixes are included. Late means the same core roster appeared after the pro first fielded it. Different times means every count was reached separately. A missing count stayed short through the end of the drill. The listed types can overlap. Check the build and its production receipts before changing timings.",
        "",
        "| Matchup | Pro losses by five | Comparisons | On time | Late | Different times | Count missing | Most frequent counts never reached |",
        "|---|---|---:|---:|---:|---:|---:|---|",
    ]
    cohorts = defaultdict(list)
    for row in rows:
        if row["minute"] == 5 and row["local_prefix"]:
            cohorts[row["matchup"], not row["before_loss"]].append(row)
    for (matchup, lost), group in sorted(cohorts.items()):
        counts = Counter(core_result(r) for r in group)
        gaps = Counter(
            k
            for r in group
            for k in r["never_filled"]
            if category(k) != "infrastructure"
        )
        common = ", ".join(f"{k} ({n})" for k, n in gaps.most_common(3))
        lines.append(
            f"| {matchup} | {'yes' if lost else 'no'} | {len(group)} | "
            f"{counts['on time']} | {counts['late']} | {counts['different times']} | "
            f"{counts['count missing']} | {common or 'none'} |"
        )
    by_case = defaultdict(list)
    for r in rows:
        by_case[r["id"], r["minute"]].append(r)
    for quiet_only in (True, False):
        lines += [
            "",
            "## "
            + (
                "Before the first known enemy kill"
                if quiet_only
                else "After a known enemy kill"
            ),
            "",
            "| Drill | Prefix | Minute | Sides | Core reached | By pro time | Ahead | Full by pro time | Most frequent missing types |",
            "|---|---|---:|---:|---:|---:|---:|---:|---|",
        ]
        for bot in sorted(quiet, key=lambda b: b["id"]):
            for minute in (2, 3, 4, 5):
                data = [
                    r
                    for r in by_case[bot["id"], minute]
                    if r["before_loss"] == quiet_only
                ]
                if not data:
                    continue
                s = summarize(data, lead)
                gaps = ", ".join(f"{k} ({v})" for k, v in s["common_gaps"][:3])
                prefix = "yes" if bot["context"]["prefix"] else "no"
                lines.append(
                    f"| {bot['id']} | {prefix} | {minute} | {s['sides']} | {s['core_achieved']} | {s['core_on_time']} | {s['core_ahead']} | {s['on_time']} | {gaps or 'none'} |"
                )
    ungraded = sorted({b["matchup"] for b in quiet} - {r["matchup"] for r in rows})
    lines.extend(
        [
            "",
            "No eligible sides for " + ", ".join(ungraded) + "."
            if ungraded
            else "All listed standard matchups have at least one eligible side.",
            "Rush profiles are outside the standard opening cohorts.",
        ]
    )
    return "\n".join(lines) + "\n"


def publish(quiet, refs, out, split="validation", lead=10):
    if not quiet or not 0 < lead < 100:
        raise ValueError(
            "need standard quiet replays and a lead percentage between 0 and 100"
        )
    rows = list(score(quiet, refs))
    out.mkdir(parents=True, exist_ok=True)

    def write(name, value):
        (out / name).write_text(
            json.dumps(value, sort_keys=True, allow_nan=False) + "\n"
        )

    def details(r):
        return {k: v for k, v in r.items() if k != "frames"}

    write(
        "context.json",
        {
            "split": split,
            "quiet": [details(q) for q in quiet],
            "pro": [details(r) for r in refs],
        },
    )
    write("targets.json", {"lead_pct": lead, "split": split, "results": rows})
    with (out / "targets.csv").open("w", newline="") as f:
        if rows:
            writer = csv.DictWriter(f, fieldnames=rows[0].keys())
            writer.writeheader()
            for r in rows:
                writer.writerow(
                    {
                        k: json.dumps(v, sort_keys=True) if isinstance(v, dict) else v
                        for k, v in r.items()
                    }
                )
    games = {}
    for r in refs:
        g = games.setdefault(
            r["sha"], {"split": split, "sides": [], "build": r["build"]}
        )
        g["sides"].append({**details(r), **r["context"]})
    local = [
        {
            **details(q),
            **q["context"],
            "arm": "Random" if q["id"].startswith("X-") else "Fixed",
        }
        for q in quiet
    ]
    _, html = production_report(list(games.values()), local)
    (out / "production.html").write_text(html)
    (out / "economy.md").write_text(economy(quiet, refs))
    (out / "report.md").write_text(render(quiet, rows, lead, split))
    print(
        f"{len(quiet)} quiet drills, {len(refs)} professional sides, {len(rows)} comparisons in {out}"
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("matrix", type=Path)
    parser.add_argument("reference", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--lead-pct", type=float, default=10)
    parser.add_argument(
        "--split", choices=("train", "validation"), default="validation"
    )
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()
    quiet = load_quiet(args.matrix)
    refs = load_pro(args.reference, split=args.split, jobs=args.jobs)
    publish(quiet, refs, args.output, args.split, args.lead_pct)
    compare_sites(quiet, args.reference, args.output, args.split, args.jobs, refs)


if __name__ == "__main__":
    main()
