"""Save a coherent snapshot of coverage, defense priorities and simultaneous fights."""

import argparse
import fcntl
import hashlib
import json
import tempfile
from pathlib import Path

import curriculum
import parallel_contacts


def study(arena, batches):
    runtime = arena.resolve() / "eval-loop/runtime"
    folder = runtime / "play/decisions"
    # Take the existing review lock in shared mode. Never start a refresh
    # or rank a partly published set of decisions.
    with (folder / "sync.lock").open("rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_SH)
        if (folder / "pending").exists():
            raise ValueError(
                "unfinished decision review, refresh the replay dashboard first"
            )
        practice = curriculum.report(folder, batches)
        fights = parallel_contacts.report(folder)
        if (
            fights["source_sha256"]["exposure.js"]
            != practice["source_sha256"]["exposure.js"]
        ):
            raise ValueError("ladder sample changed during review")
        inputs = {k: (folder / k).read_bytes() for k in practice["source_sha256"]}
        if any(
            hashlib.sha256(raw).hexdigest() != practice["source_sha256"][name]
            for name, raw in inputs.items()
        ):
            raise ValueError("dashboard exports changed during review")

    checks = runtime / "checks"
    checks.mkdir(exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="situation-study-", dir=checks))
    for name, raw in inputs.items():
        (out / name).write_bytes(raw)
    for name, data in (("curriculum", practice), ("contacts", fights)):
        (out / f"{name}.json").write_text(
            json.dumps(data, sort_keys=True, indent=2, allow_nan=False) + "\n"
        )
    return out, practice, fights


def print_matchups(rows):
    print(
        "Busy defense means another contact in the preceding 30 seconds or on the same tick."
    )
    print("New counts first detailed matches in the latest batches.")
    print(
        "Build  Entry       Match  Games  Visits  Detail  Repeat  New   Busy defenses  Detail  Repeat  New"
    )
    for row in rows:
        busy = row["busy_defense"]
        print(
            f"{row['build']:5}  {row['entry']:11} {row['match']:5} {row['games']:6} "
            f"{row['visits']:7} {row['total']['detail']:7} {row['total']['repeat']:7} "
            f"{row['latest']['detail']:4} {busy['visits']:15} "
            f"{busy['total']['detail']:7} {busy['total']['repeat']:7} "
            f"{busy['latest']['detail']:4}"
        )


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("arena", type=Path, help="local arena directory")
    p.add_argument("--batches", type=int, default=10)
    p.add_argument(
        "--matchups",
        action="store_true",
        help="show ladder coverage by game build, entry and actual matchup",
    )
    p.add_argument(
        "--redirects",
        action="store_true",
        help="follow workers across the map after orders near paired contacts",
    )
    p.add_argument(
        "--learning",
        action="store_true",
        help="compare recent training batches to equal repeat practice on held-out games (PyTorch)",
    )
    p.add_argument(
        "--targeted",
        action="store_true",
        help="test rare ladder defenses against equal random practice (PyTorch)",
    )
    args = p.parse_args()
    out, practice, fights = study(args.arena, args.batches)
    print(out)
    local = practice["local"]["latest"]
    print(
        f"{local['games']} local games in {local['batches']} batches, "
        f"{local['novel']} of {local['visits']} visits with new details or types"
    )
    print(
        "Ladder visits                         Total   Detailed   Repeat   New detailed"
    )
    for key, row in [
        ("All", practice["ladder"]["all"]),
        *practice["ladder"]["by_role"].items(),
        *[
            ("defend with other contacts", r)
            for r in practice["ladder"]["by_role_parallel"]
            if r["role"] == "defend" and r["parallel"]
        ],
    ]:
        print(
            f"{key:35} {row['visits']:7} {row['total']['detail']:10} "
            f"{row['total']['repeat']:8} {row['latest']['detail']:14}"
        )
    if args.matchups:
        print_matchups(practice["ladder"]["by_entry_matchup"])
    c = fights["counts"]
    print(
        f"{c['pairs']} distinct-base pairs in {c['games']} games, "
        f"{c['pairs_without_worker_loss']} pairs without worker loss"
    )
    if args.learning:
        import practice_learning

        practice_learning.show(practice_learning.study(args.arena, args.batches, out))
    if args.targeted:
        import targeted_practice

        targeted_practice.study(args.arena, args.batches, out)
    if args.redirects:
        import worker_redirects

        follow = worker_redirects.report(args.arena, out)
        (out / "redirects.json").write_text(
            json.dumps(follow, sort_keys=True, indent=2, allow_nan=False) + "\n"
        )
        print(
            f"Worker orders in {follow['included_games']} games, "
            f"{len(follow['excluded'])} excluded, {follow['incomplete_moves']} short follow-ups"
        )
        for key in ("groups", "redirects"):
            workers = follow[key]
            print(
                f"{key} across the map, {workers['workers']} workers, "
                f"{workers['lost_after_first']} killed within 30s of first order, "
                f"{workers['lost']} within 30s of any order"
            )
    print(
        "Most games with worker damage after a defense lacking a detailed local match"
    )
    for r in practice["defense_priorities"][:5]:
        print(
            f"{r['entry']} {r['match']} {r['threat']} at {r['site']}, {r['phase']}, "
            f"{'busy' if r['parallel'] else 'isolated'} in {r['damage_games']} games, won {r['wins']}"
        )
        print(r["examples"][0]["url"])


if __name__ == "__main__":
    main()
