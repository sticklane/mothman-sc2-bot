"""Compare Rust ladder macro actions with held-out pro sides by phase and matchup."""

import argparse
import json
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from maxout_mechanics import STOP, decode
from maxout_mechanics_report import MODES, NAMES, NO_CONFIRMATION, summarize
from maxout_model import read_jsonl, split_rows
from scorecard import ENGINES, RUSH_ENTRIES


def ladder_side(pin):
    """Use the pinned account and side, even in mirrors and Random games."""
    if pin["side"] not in (1, 2) or ENGINES.get(pin["cohort"]) != "rust":
        raise ValueError("expected a Rust account and side 1 or 2")
    if not pin["sha"]:
        raise ValueError("missing ladder replay digest")
    race = pin["cohort"].removeprefix("Mothman-")[0]
    if race != "X" and not pin["matchup"].startswith(race + "v"):
        raise ValueError("fixed account does not match resolved race")
    sides = decode(pin["path"], expected_sha=pin["sha"], through=2 * STOP)
    row = sides[pin["side"] - 1]
    if row["matchup"] != pin["matchup"] or row["side"] != pin["side"]:
        raise ValueError(f"ladder side mismatch in {pin['path']}")
    return dict(
        row,
        split="ladder",
        **{k: pin[k] for k in ("cohort", "id", "opponent", "played") if k in pin},
    )


def phase_cell(rows, name, start):
    status = "attempt" if name in NO_CONFIRMATION else "confirmed"
    data = summarize(rows, name, status, start + STOP, phase_start=start)
    if not data:
        return "n/a"
    return (
        f"{data['rate']:.3f} ({data['total']} in {data['minutes']:.1f}, "
        f"{data['users']}/{data['n']})"
    )


def report(pro, ladder, since):
    validation = split_rows(pro, ladder)["validation"]
    recent = [r for r in validation if (r["year"] or 0) >= since]
    if not recent or not ladder:
        raise ValueError("need recent professional validation and ladder games")
    if any(r["through"] < min(r["end"], 2 * STOP) for r in recent + ladder):
        raise ValueError("export both inputs through ten minutes or game end")
    groups = [recent] + [
        [r for r in ladder if (r["cohort"] in RUSH_ENTRIES) == rush]
        for rush in (False, True)
    ]
    out = [
        "# Macro actions by phase and resolved matchup",
        "",
        (
            f"{len(recent)} sides from {len({r['sha'] for r in recent})} held-out pro games "
            f"since {since}. {len(ladder)} Rust ladder games. Random uses the race played. "
            "The reference includes all openings. Check builds, patches, pressure and "
            "game lengths before interpreting differences."
        ),
        "",
        (
            "Each cell gives actions per caster-minute, then total actions in exposed minutes "
            "and sides using the action over exposed sides. Count each Nexus, Queen, grounded "
            "Orbital or parent tumor through game end. Spent tumors can inflate exposure. "
            "Presence alone cannot establish energy or readiness. Missing or unexposed "
            "observations are excluded."
        ),
        "",
        (
            "Chrono Boost and Scanner Sweep count commands. MULEs count births. "
            "Creep uses tumor foundations. Inject uses linked larval bursts, which can "
            "land in a later interval than the order."
        ),
    ]
    for start in (0, STOP):
        out.extend(
            [
                "",
                "## After 5:00 through 10:00" if start else "## Through 5:00",
                "",
                "| Matchup | Action | Pro | Standard | Rush |",
                "|---|---|---:|---:|---:|",
            ]
        )
        for suffix in ("", "vP", "vT", "vZ"):
            for race, moves in MODES.items():
                matchup = race + suffix
                samples = [
                    [r for r in rows if r["matchup"].startswith(matchup)]
                    for rows in groups
                ]
                for name in moves:
                    cells = [phase_cell(rows, name, start) for rows in samples]
                    out.append("| " + " | ".join([matchup, NAMES[name], *cells]) + " |")
    return "\n".join(out) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pro", type=Path, required=True)
    parser.add_argument("--ladder", type=Path, nargs="+", required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--since", type=int, default=2025)
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()
    pins = read_jsonl(args.ladder)
    if len({r["sha"] for r in pins}) != len(pins):
        parser.error("expected one external Rust side per ladder replay")
    with ProcessPoolExecutor(max_workers=args.jobs) as pool:
        sides = list(pool.map(ladder_side, pins, chunksize=4))
    text = report(read_jsonl([args.pro]), sides, args.since)
    args.out.mkdir(parents=True, exist_ok=False)
    with (args.out / "ladder.jsonl").open("x") as target:
        for row in sides:
            target.write(json.dumps(row, separators=(",", ":")) + "\n")
    (args.out / "profiles.md").write_text(text)


if __name__ == "__main__":
    main()
