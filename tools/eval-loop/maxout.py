"""Run or rescore the Rust macro matrix against an inactive SC2 opponent."""

import argparse
import json
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import maxout_duel
from maxout_books import compare
from maxout_review import analyze
from native_opening import sha256

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from maxout_cases import cases

LOOPS_PER_MINUTE = 1344


def elapsed(loops):
    if loops is None:
        return "-"
    mins, secs = divmod(round(60 * loops / LOOPS_PER_MINUTE), 60)
    return f"{mins}:{secs:02}"


def summarize(report):
    host, cell = report["host"], report["case"]
    review = analyze(host)
    if (host["result"] == "Maxed" and review["first_used_200"] != host["end_tick"]) or (
        host["result"] == "Limit" and review["first_used_200"] is not None
    ):
        raise ValueError("drill did not stop on the first observed max-out")
    last = host["checkpoints"][-1]
    rush = host.get("rush", {})
    return {
        **cell,
        **{
            key: report[key]
            for key in (
                "binary_sha256",
                "map",
                "map_sha256",
                "replay_sha256",
                "replay_path",
            )
        },
        "seed": host["seed"],
        "limit": host["loop_limit"],
        "end_tick": host["end_tick"],
        "result": host["result"],
        "final": last,
        "stats": host["stats"],
        "rush_exit": rush.get("exit"),
        "reference": compare(host, cell["opponent"]),
        **review,
    }


def run_cell(cell, binary, map_path, out, seed, limit, review_only):
    name = cell["id"]
    replay = out / (name + ".SC2Replay")
    trace = out / (name + ".json")
    if trace.exists():
        report = json.loads(trace.read_bytes())
    else:
        if review_only:
            raise FileNotFoundError(trace)
        report = maxout_duel.run(
            binary,
            map_path,
            seed,
            cell["race"],
            cell["opponent"],
            cell["policy"],
            limit,
            replay,
        )
        report["case"] = cell
        with trace.open("x") as file:
            json.dump(report, file, separators=(",", ":"))
    if (
        report["case"] != cell
        or report["map"] != map_path.name
        or report["map_sha256"] != sha256(map_path)
        or report["binary_sha256"] != sha256(binary)
        or Path(report["replay_path"]) != replay
        or report["replay_sha256"] != sha256(replay)
    ):
        raise ValueError(
            f"{name} inputs or replay changed, use a fresh output directory"
        )
    host = report["host"]
    maxout_duel.verify(
        host, report["guest"], seed, cell["race"], cell["opponent"], limit
    )
    if host["opponent_requested"] != cell["opponent"] or any(
        bool(host.get(k)) != cell["policy"].get(k, False)
        for k in maxout_duel.POLICY_FLAGS
    ):
        raise ValueError(f"{name} host launched with an unexpected opponent or policy")
    result = summarize(report)
    print(name, result["result"], elapsed(result["end_tick"]), flush=True)
    return result


def markdown(rows):
    passed = sum(r["result"] == "Maxed" for r in rows)
    lines = [
        "# Unchallenged Rust openings",
        "",
        f"{passed} of {len(rows)} reached 200 used supply with 200 capacity. Map {rows[0]['map']}, seed {rows[0]['seed']}, time limit {elapsed(rows[0]['limit'])}.",
        "",
        "The opposing client issues zero commands. X and XR use their release flags with each race pinned. Waves stage on the home side. Times are game minutes and seconds rounded to the nearest second. Used supply includes queued units.",
        "",
        "Select a case for the replay. Capped time counts observations at or above the current limit below 200. The 199 column counts time at 199/200. Bank is peak minerals. The flat column shows the longest unchanged supply interval with at least 400 minerals.",
        "",
        "| Case | 60 | 100 | 160 | Cap 200 | Used 200 | End | Capped | 199 | Bank | Flat | Errors |",
        "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for row in rows:
        milestones = {m["supply"]: elapsed(m["tick"]) for m in row["supply_milestones"]}
        flat = row["longest_banked_flat_supply"]
        stats = row["stats"]
        errors = sum(stats["rejected"].values()) + sum(stats["delayed_errors"].values())
        line = [
            f"[{row['id']}]({row['id']}.SC2Replay)",
            milestones[60],
            milestones[100],
            milestones[160],
            elapsed(row["first_cap_200"]),
            milestones[200],
            f"{row['final']['used']}/{row['final']['cap']}",
            elapsed(row["supply_at_cap"]["total_loops"]),
            elapsed(row["last_slot_wait"]["total_loops"]),
            str(row["largest_bank"]["minerals"]),
            f"{elapsed(flat['loops'])} at {flat['used']}" if flat else "-",
            str(errors),
        ]
        lines.append("| " + " | ".join(line) + " |")
    lines += [
        "",
        "## First waits and reference differences",
        "",
        "The first wait lasts at least five seconds. Worker and army waits are opportunities to inspect. Other obligations can prevent a purchase. Reference steps compare the order of accepted commands with a matchup book. A step seen elsewhere may have been ordered earlier. These books do not control the bot.",
        "",
        "Opening idle shows the longest wait with the worker goal met, a free worker slot, at least 400 minerals and basic army production still locked. The goal is the planner's own count, which can exclude workers inside gas structures.",
        "",
        "| Trace | First wait | Opening idle | Rush exit | First out-of-sequence reference step |",
        "|---|---|---|---|---|",
    ]
    for row in rows:
        wait = row["first_meaningful_wait"]
        gap = (row["reference"] or {}).get("first_unmatched_reached_step")
        exit_kind = next(iter(row["rush_exit"] or {}), "-")
        idle = row["opening_idle_at_goal"]
        idle_time = (
            f"{elapsed(idle['loops'])} at {idle['worker_goal']} workers, {idle['peak_minerals']} minerals"
            if idle
            else "-"
        )
        desc = (
            f"{elapsed(wait['start'])} {wait['kind'].replace('_', ' ')} for {elapsed(wait['loops'])}"
            if wait
            else "-"
        )
        ref = f"{gap['target']} ({gap['status'].replace('_', ' ')})" if gap else "-"
        lines.append(
            f"| [{row['id']}]({row['id']}.json) | {desc} | {idle_time} | {exit_kind} | {ref} |"
        )
    lines.extend(["", "## Order errors", ""])
    errors = [
        f"* [{r['id']}]({r['id']}.json) recorded {count} {kind}{'s' if count != 1 else ''} for {key}."
        for r in rows
        for field, kind in [
            ("rejected", "immediate rejection"),
            ("delayed_errors", "deferred error"),
        ]
        for key, count in r["stats"][field].items()
    ]
    lines.extend(errors or ["SC2 reported no immediate or deferred errors."])
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("ladder", type=Path)
    parser.add_argument("map", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--seed", type=int, default=789)
    parser.add_argument("--minutes", type=int, default=20)
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument(
        "--case",
        action="append",
        help="repeat to select specific IDs such as T-v-Z or XR-P-v-T",
    )
    parser.add_argument(
        "--review-only", action="store_true", help="require saved games"
    )
    args = parser.parse_args()
    if args.jobs < 1 or args.minutes < 1:
        parser.error("minutes and jobs must be positive")
    matrix = cases(args.ladder)
    if args.case:
        matrix = [c for c in matrix if c["id"] in args.case]
        if len(matrix) != len(args.case):
            parser.error("unknown or duplicate case")
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)

    def run(cell):
        return run_cell(
            cell,
            args.binary,
            args.map,
            out,
            args.seed,
            args.minutes * LOOPS_PER_MINUTE,
            args.review_only,
        )

    with ThreadPoolExecutor(args.jobs) as pool:
        rows = list(pool.map(run, matrix))
    label = "selection" if args.case else "matrix"
    (out / f"{label}.json").write_text(json.dumps(rows, indent=2) + "\n")
    (out / f"{label}.md").write_text(markdown(rows))
    return int(any(r["result"] != "Maxed" for r in rows))


if __name__ == "__main__":
    raise SystemExit(main())
