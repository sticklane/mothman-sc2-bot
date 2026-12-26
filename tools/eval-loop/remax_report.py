"""Summarize the replay analyzer's observed recovery and composition changes."""

import argparse
import json
from collections import Counter
from pathlib import Path
from statistics import median

COHORTS = ("Pro 2025+", "Pro 2024", "Rust standard", "Rust rush")
HORIZON = 60


def cohort(row):
    source = row["source"]
    if source in ("standard", "rush"):
        return "Rust " + source
    year = row.get("year")
    if year and year >= 2025:
        return COHORTS[0]
    if year == 2024:
        return COHORTS[1]
    return None


def recovery(rows, metric, horizon=HORIZON):
    counts = Counter()
    for row in rows:
        if not row.get("after") or row.get("follow_s") is None:
            counts["missing"] += 1
        elif metric == "remax_s" and (
            not row["previous_max"] or row["after"]["supply"] >= 200
        ):
            counts["ineligible"] += 1
        elif row.get(metric) is not None and row[metric] <= horizon:
            counts["recovered"] += 1
        elif row["follow_s"] >= horizon:
            counts["observed_unrecovered"] += 1
        else:
            counts[row["stopped_by"]] += 1
    return counts


def recovery_cell(counts):
    done = counts["recovered"]
    known = done + counts["observed_unrecovered"]
    return (f"{done}/{known} ({done / known:.0%})" if known else "0/0") + (
        f" • {counts['next_fight']}/{counts['game_end']}/"
        f"{counts['missing']}/{counts['ineligible']}"
    )


def typical(values, signed=False):
    values = list(values)
    return format(median(values), "+,.0f" if signed else ",.0f") if values else "n/a"


def stock(rows):
    counts = Counter()
    for row in rows:
        frame = row.get("60")
        if not frame or "advanced" not in frame:
            counts["missing"] += 1
            continue
        before = row["advanced"]
        after = frame["advanced"]
        if not before and after:
            counts["first_stock"] += 1
        if after.keys() - before.keys():
            counts["new_type"] += 1
        if sum(after.values()) > sum(before.values()):
            counts["above_pre"] += 1
        if sum(after.values()) > sum(row["advanced_at_end"].values()):
            counts["above_end"] += 1
        counts["observed"] += 1
    return counts


def cohorts(sides, fights, subdivisions):
    for division in subdivisions:
        for label in COHORTS:

            def matches(row, label=label, division=division):
                return cohort(row) == label and (
                    division == "All" or row["matchup"].startswith(division)
                )

            ss = [row for row in sides if matches(row)]
            fs = [row for row in fights if matches(row)]
            if ss or fs:
                yield division, label, ss, fs


def fmt_row(*cells):
    return "| " + " | ".join(map(str, cells)) + " |"


def report(sides, fights):
    groups = list(cohorts(sides, fights, ["All", "P", "T", "Z"]))
    matchup_groups = list(
        cohorts(sides, fights, sorted({row["matchup"] for row in sides}))
    )
    out = [
        "# Late fights, recovery, and advanced army",
        "",
        (
            "This replay sample compares directional player-sides from 2025 and later pro games, "
            "2024 pro games, and pinned Rust standard and rush ladder entries. "
            "Rows describe recorded games under distinct matchups, opponents, and replay builds. "
            "A fight can contribute both sides or several observations from one game."
        ),
        "",
        (
            "We use an explicit tech group for comparison. It includes Thors, Battlecruisers, Colossi, "
            "Disruptors, Carriers, Tempests, Motherships, Ultralisks, Brood Lords, Vipers and Lurkers "
            "after Lurker Range or Digging Claws. A Hive alone does not count. A recorded death or "
            "credited kill establishes direct contact. Stock elsewhere on the map is listed separately."
        ),
        "",
        (
            "Trades use estimated replacement costs from the Arena patch, with minerals and gas weighted "
            "equally. They exclude workers, buildings and uncredited damage. Simultaneous fronts share "
            "a production economy and count together. Pro and Rust engagements can differ in duration."
        ),
        "",
        (
            "The analyzer groups combat casualties separated by at most eight seconds. A side enters the "
            "fight sample with at least 150 supply before contact and at least 1,000 and 20% of its "
            "prefight army value lost. Recovery starts at the last casualty. Army recovery means regaining "
            "prefight tracker army value. Remax requires a recorded 200 supply in the minute before "
            "the fight and an immediate postfight sample below 200."
        ),
        "",
        (
            "Each recovery cell gives successes among windows whose 60-second outcome was observable, "
            "then counts censored by the next fight and by game end, missing a timely postfight sample, "
            "and ineligible, in that order. Early recoveries count even when later follow-up is short. "
            "These rates describe available outcomes. Follow-up can end sooner in worse positions."
        ),
    ]
    zerg = [(label, fs) for key, label, _, fs in groups if key == "Z"]
    if zerg:
        out += ["", "## Zerg in this sample", ""]
        for label, fs in zerg:
            changes = stock(fs)
            direct = [row for row in fs if row["contact"]]
            army = recovery(fs, "army_s")
            rem = recovery(fs, "remax_s")
            army_n = army["recovered"] + army["observed_unrecovered"]
            rem_n = rem["recovered"] + rem["observed_unrecovered"]
            trade = typical((r["killed"] - r["loss"] for r in direct), signed=True)
            out.append(
                f"- **{label}.** {army['recovered']}/{army_n} observable army recoveries and "
                f"{rem['recovered']}/{rem_n} observable remaxes by 60 seconds. "
                f"{changes['new_type']}/{changes['observed']} observed follow-ups gained an "
                f"advanced unit type absent before the fight. "
                f"Median trade in {len(direct)} direct-contact windows was {trade}."
            )
        out += [
            "",
            (
                "Rust’s observed remax and composition denominators are small. These comparisons "
                "cannot isolate how much a technology transition or earlier replacement production "
                "would have changed the outcome."
            ),
        ]
    for heading, scope in (
        ("Recovery by race", groups),
        ("Recovery by matchup", matchup_groups),
    ):
        out += [
            "",
            f"## {heading}",
            "",
            "| Side | Cohort | Replay sides | Hit 200 | Fight sides | Army by 60s | Remax by 60s |",
            "|---|---|---:|---:|---:|---|---|",
        ]
        for key, label, ss, fs in scope:
            out.append(
                fmt_row(
                    key,
                    label,
                    len(ss),
                    sum(row["peak"] >= 200 for row in ss),
                    len(fs),
                    recovery_cell(recovery(fs, "army_s")),
                    recovery_cell(recovery(fs, "remax_s")),
                )
            )
    out += [
        "",
        "## Advanced army at roughly 60 seconds",
        "",
        (
            "Each count uses the first tracker sample at or within eight seconds after the 60-second "
            "mark and before the next fight. Advanced stock is a tracked unit inventory, including "
            "Hive-era upgraded Lurkers. New stock means the side had none before the fight. New type "
            "can coexist with a fall in total count. Stock changes may also reflect further losses, "
            "completed earlier production, or an upgrade that changes eligibility."
        ),
        "",
        "| Side | Cohort | Observed | Missing | New stock | New type | Above prefight stock | Above fight-end stock |",
        "|---|---|---:|---:|---:|---:|---:|---:|",
    ]
    for key, label, _, fs in groups + matchup_groups:
        data = stock(fs)
        out.append(
            fmt_row(
                key,
                label,
                *(
                    data[k]
                    for k in (
                        "observed",
                        "missing",
                        "first_stock",
                        "new_type",
                        "above_pre",
                        "above_end",
                    )
                ),
            )
        )
    out += [
        "",
        "## Credited trades and investment",
        "",
        (
            "Direct contact means a tracked advanced enemy unit died to this side or received credit "
            "for a casualty in the window. Enemy stock alone is weaker evidence of involvement. "
            "Trade is the median tracked killed value minus lost value. Investment is the median "
            "tracker value in training at paired snapshots, shown before and just after the fight "
            "and separately before and roughly 60 seconds after. Queue stock can decline when work completes. "
            "These are unadjusted descriptions. A recorded kill credit gives no measure of damage dealt."
        ),
        "",
        "| Side | Cohort | Enemy advanced evidence | Fights | Trade | Immediate pairs | Training before → after | 60s pairs | Training before → 60s |",
        "|---|---|---|---:|---:|---:|---|---:|---|",
    ]
    for key, label, _, fs in groups + matchup_groups:
        for name, rows in (
            ("Direct", [r for r in fs if r["contact"]]),
            (
                "Prefight stock only",
                [r for r in fs if not r["contact"] and r["opponent"]],
            ),
            (
                "Neither recorded",
                [r for r in fs if not r["contact"] and not r["opponent"]],
            ),
        ):
            if not rows:
                continue

            def paired(frame, rows=rows):
                usable = [
                    r
                    for r in rows
                    if r.get(frame)
                    and r[frame].get("training") is not None
                    and r["before"].get("training") is not None
                ]
                start = typical(r["before"]["training"] for r in usable)
                end = typical(r[frame]["training"] for r in usable)
                return len(usable), f"{start} → {end}"

            out.append(
                fmt_row(
                    key,
                    label,
                    name,
                    len(rows),
                    typical((r["killed"] - r["loss"] for r in rows), signed=True),
                    *paired("after"),
                    *paired("60"),
                )
            )
    return "\n".join(out) + "\n"


def read_jsonl(path):
    with path.open() as stream:
        return [json.loads(line) for line in stream if line.strip()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    directory = parser.parse_args().directory
    result = report(
        read_jsonl(directory / "sides.jsonl"), read_jsonl(directory / "fights.jsonl")
    )
    (directory / "report.md").write_text(result, encoding="utf-8")


if __name__ == "__main__":
    main()
