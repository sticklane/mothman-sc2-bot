"""Report quiet and opening-matched professional SC2 macro mechanics."""

import argparse
import json
from collections import Counter
from pathlib import Path
from statistics import median

from maxout_cohorts import RULES
from maxout_production import STOP
from play_review import FPS

EXPOSURE = {
    "chrono": "nexus",
    "inject": "queen",
    "tumor": "queen",
    "tumor_spread": "active_tumor",
    "mule": "orbital",
    "scan": "orbital",
}
NAMES = {
    "chrono": "Chrono Boost",
    "inject": "Inject Larva",
    "tumor": "Queen tumor",
    "tumor_spread": "Tumor spread",
    "mule": "MULE",
    "scan": "Scanner Sweep",
}
MODES = {
    "P": ("chrono",),
    "T": ("mule", "scan"),
    "Z": ("inject", "tumor", "tumor_spread"),
}
NO_CONFIRMATION = {"chrono", "scan"}


def exposure_at(row, name, through):
    frame = next(
        (f for f in reversed(row["opportunities"]) if f["tick"] <= through), None
    )
    if frame is None:
        return 0
    return frame["loops"][name] + frame["count"][name] * (through - frame["tick"])


def summarize(rows, mechanic, status, through, *, phase_start=None):
    """Report observed-side medians and pooled exposure without imputing missing casts."""
    if status == "confirmed" and mechanic in NO_CONFIRMATION:
        return None
    counts = []
    caster_ticks = 0
    for row in rows:
        if (
            (phase_start is None and row["through"] < through)
            or mechanic not in row["mechanics_available"]
            or (status == "attempt" and not row["commands_available"])
        ):
            continue
        # Quiet comparisons require the full opening. Ladder phases pool
        # only the time a caster was present, including games ending mid-phase.
        stop = min(row["through"], through)
        start = -1 if phase_start is None else phase_start
        if stop <= start:
            continue
        exposure = exposure_at(row, EXPOSURE[mechanic], stop)
        if phase_start is not None:
            exposure -= exposure_at(row, EXPOSURE[mechanic], start)
            if exposure <= 0:
                continue
        counts.append(
            sum(
                start < e["tick"] <= stop
                and e["mechanic"] == mechanic
                and e["status"] == status
                for e in row["events"]
            )
        )
        caster_ticks += exposure
    if not counts:
        return None
    minutes = caster_ticks / FPS / 60
    return {
        "n": len(counts),
        "median": median(counts),
        "total": sum(counts),
        "users": sum(value > 0 for value in counts),
        "minutes": minutes,
        "rate": sum(counts) / minutes if minutes > 0 else None,
    }


def _cell(data):
    if data is None:
        return ("n/a", "n/a", "n/a")
    return (
        f"{data['median']:.1f} (n={data['n']})",
        f"{data['minutes']:.1f}",
        f"{data['rate']:.2f}" if data["rate"] is not None else "n/a",
    )


def chrono_targets(rows, through):
    """Distinguish first and later commands and sides with no decoded attempt."""
    first, later = Counter(), Counter()
    first_ticks = []
    n = 0
    for row in rows:
        if (
            row["race"] != "Protoss"
            or row["through"] < through
            or not row["commands_available"]
            or "chrono" not in row["mechanics_available"]
        ):
            continue
        n += 1
        casts = sorted(
            (
                e
                for e in row["events"]
                if e["mechanic"] == "chrono"
                and e["status"] == "attempt"
                and e["tick"] <= through
            ),
            key=lambda e: e["tick"],
        )
        if not casts:
            first["No decoded attempt"] += 1
            continue
        first[casts[0].get("target_type") or "Unknown target"] += 1
        first_ticks.append(casts[0]["tick"])
        later.update(c.get("target_type") or "Unknown target" for c in casts[1:])
    return n, first, later, median(first_ticks) / FPS if first_ticks else None


def _targets(counts):
    return (
        ", ".join(f"{target} {count}" for target, count in counts.most_common())
        or "None"
    )


def groups(quiet, professional, since, through):
    result = {}
    for label in sorted({row["cohort"] for row in quiet}):
        rows = [row for row in quiet if row["cohort"] == label]
        result[f"Quiet {label}"] = (
            [row for row in rows if row["through"] >= through],
            len(rows),
        )
    for split in ("validation", "train"):
        rows = [
            row
            for row in professional
            if row["split"] == split
            and row["opening_matched"] is True
            and row["year"] is not None
            and row["year"] >= since
        ]
        result[f"Pro {split}"] = (
            [row for row in rows if row["through"] >= through],
            len(rows),
        )
    return result


def markdown(quiet, professional, *, since=2025, through=STOP):
    grouped = groups(quiet, professional, since, through)
    seconds = through / FPS
    out = [
        "# Macro mechanics by opening",
        "",
        (
            f"Replay window covers the first {seconds:g} game seconds. Professional rows use "
            f"matching standard opening prefixes since {since}, with validation and training shown separately. "
            "Quiet rows list the executed book when present. An ordinary quiet run represents its own build."
        ),
        "",
        (
            "Counts are per-side medians. Rates pool observed caster-minutes across the contributing sides. "
            "Queen, Nexus and grounded Orbital time measure completed unit presence. Tumor spread uses "
            "burrowed tumor-minutes, including spent parents. The replay does not expose energy readiness, "
            "a reusable tumor count or creep area. Zero caster-minutes yields no rate."
        ),
        "",
        (
            "Attempts are decoded commands. Tracker-confirmed counts are MULE births, Queen or recursive "
            "tumor foundations, and same-hall larval bursts correlated to an Inject command. Confirmations "
            "and attempts may have different coverage. Chrono Boost buffs and Scan effects have no usable "
            "tracker confirmation here. Samples under five sides are marked small."
        ),
        "",
        "| Cohort | Sides analyzed / selected | Replay builds |",
        "|---|---:|---|",
    ]
    for label, (rows, count) in grouped.items():
        builds = ", ".join(map(str, sorted({row["build"] for row in rows}))) or "n/a"
        out.append(f"| {label} | {len(rows)} / {count} | {builds} |")
    for matchup, opening in RULES.items():
        out.extend(("", f"## {matchup}", "", opening, ""))
        scoped = {
            label: [row for row in rows if row["matchup"] == matchup]
            for label, (rows, _) in grouped.items()
        }
        named = sorted(
            {
                row["book"]
                for row in quiet
                if row["matchup"] == matchup and row.get("book")
            }
        )
        if named:
            out.extend((f"Quiet book used {', '.join(named)}.", ""))
        out.extend(
            (
                (
                    "| Mechanic | Cohort | Commands per side | Command caster-min | Commands per caster-min | "
                    "Confirmed per side | Confirmed caster-min | Confirmed per caster-min |"
                ),
                "|---|---|---:|---:|---:|---:|---:|---:|",
            )
        )
        for mechanic in MODES[matchup[0]]:
            for label, rows in scoped.items():
                attempts = summarize(rows, mechanic, "attempt", through)
                confirmed = summarize(rows, mechanic, "confirmed", through)
                if not rows:
                    cohort = f"{label} (no sides)"
                elif (
                    min(
                        (v["n"] for v in (attempts, confirmed) if v is not None),
                        default=len(rows),
                    )
                    < 5
                ):
                    cohort = f"{label} (small)"
                else:
                    cohort = label
                values = " | ".join((*_cell(attempts), *_cell(confirmed)))
                out.append(f"| {NAMES[mechanic]} | {cohort} | {values} |")

    out.extend(
        (
            "",
            "## Chrono Boost targets",
            "",
            "| Matchup | Cohort | Observable sides | First target, sides | First attempt median | Later targets, commands |",
            "|---|---|---:|---|---:|---|",
        )
    )
    for matchup in ("All Protoss", "PvP", "PvT", "PvZ"):
        for label, (rows, _) in grouped.items():
            scoped = (
                rows
                if matchup == "All Protoss"
                else (r for r in rows if r["matchup"] == matchup)
            )
            n, first, later, when = chrono_targets(scoped, through)
            if not n:
                continue
            time = f"{when:.1f} s" if when is not None else "n/a"
            out.append(
                f"| {matchup} | {label} | {n} | {_targets(first)} | {time} | {_targets(later)} |"
            )
    return "\n".join(out) + "\n"


def _jsonl(path):
    with path.open() as lines:
        return [json.loads(line) for line in lines]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--quiet", type=Path, required=True)
    parser.add_argument("--pro", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--since", type=int, default=2025)
    parser.add_argument("--through", type=int, default=STOP)
    args = parser.parse_args()
    if not 0 < args.through <= STOP:
        parser.error(f"--through must be between 1 and {STOP} loops")
    text = markdown(
        _jsonl(args.quiet), _jsonl(args.pro), since=args.since, through=args.through
    )
    with args.output.open("x") as output:
        output.write(text)


if __name__ == "__main__":
    main()
