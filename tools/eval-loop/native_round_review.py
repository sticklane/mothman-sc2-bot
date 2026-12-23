"""Check a local Rust vs Racket round against its staging manifest and replays."""

import argparse
import hashlib
import json
import math
import zipfile
from pathlib import Path

from assault_study import score
from clips import WORKERS, check_commands
from native_opening import sha256
from play_review import BASE
from replay_losses import parse_losses

SLOTS = {f"Mothman-{suffix}" for suffix in "PTZX"}


def before_worker_loss(game):
    """Separate pressure away from home from the eventual economic collapse."""
    home, away = (game["bases"][side][1:] for side in ("1", "2"))
    first = min(
        (
            tick
            for tick, owner, kind, *_ in game["kills"]
            if owner == 1 and kind in WORKERS
        ),
        default=None,
    )
    prior = [r for r in game["kills"] if first is None or r[0] < first]
    forward = [r for r in prior if math.dist(r[3:5], away) < math.dist(r[3:5], home)]
    return {
        "first_worker_loss": first,
        # Cumulative production, including replacements and macro Hatcheries.
        "production": {
            label: {
                "new_workers": sum(
                    owner == side
                    and kind in WORKERS
                    and tick > 0
                    and (first is None or tick < first)
                    for tick, owner, kind, *_ in game["born"]
                ),
                "completed_town_halls": sum(
                    owner == side
                    and kind in BASE
                    and done is not None
                    and (first is None or done < first)
                    for _, owner, kind, _, _, done, *_ in game["buildings"]
                ),
            }
            for side, label in ((1, "rust"), (2, "racket"))
        },
        "rust": score(prior, 1),
        "racket": score(prior, 2),
        "rust_nearer_enemy_start": score(forward, 1),
    }


def confirmed_exit(row, path, game, *, side=1):
    """A saved replay at the proxy time limit does not confirm a clean client exit."""
    results = {"Win": ("Victory",), "Loss": ("Defeat",), "Tie": ("Tie", "Limit")}
    log_key = "our_log_path" if side == 1 else "opp_log_path"
    if side not in (1, 2) or not row.get(log_key):
        return False
    log = Path(row[log_key]).resolve()
    name = row[f"bot{side}"]
    expected = path.parent.parent / "logs" / f"{path.stem}_{name}.log"
    if log != expected or not log.is_file():
        return False
    try:
        report = json.loads(log.read_text())
    except (ValueError, OSError):
        return False
    outcome = row["outcome"]
    if side == 2:
        outcome = {"Win": "Loss", "Loss": "Win", "Tie": "Tie"}.get(outcome)
    return (
        isinstance(report, dict)
        and report.get("end_tick") == game["end"]
        and report.get("result") in results.get(outcome, ())
        and report.get("player_id") == side
        and report.get("race")
        == {"P": "Protoss", "T": "Terran", "Z": "Zerg"}.get(game["bases"][str(side)][0])
    )


def review_match(row, folder, limit):
    path = Path(row["replay_path"]).resolve()
    if not path.is_relative_to((folder / "replays").resolve()):
        raise ValueError("replay outside this run")
    game = parse_losses(path)
    slot = row["bot1"]
    confirmed = confirmed_exit(row, path, game)
    # An extra controller tick requires independent evidence of a decisive finish.
    offset = row["game_steps"] - game["end"]
    if (
        game["names"] != [slot, row["bot2"]]
        or (
            offset != 0
            and not (offset == 1 and confirmed and row["outcome"] in ("Win", "Loss"))
        )
        or game["map"].replace(" ", "") != row["map"].replace(" ", "")
        or check_commands(path)
    ):
        raise ValueError(f"{slot} replay or participation mismatch")
    races = [game["bases"][i][0] for i in ("1", "2")]
    expected = (slot[-1], row["bot2"][-2])
    if any(
        r not in ("P", "T", "Z") or e not in ("X", r) for e, r in zip(expected, races)
    ):
        raise ValueError(f"{slot} race mismatch")
    result = {
        "Player1Win": ("Win", [1, 2]),
        "Player2Win": ("Loss", [2, 1]),
        "Tie": ("Tie", [0, 0]),
    }.get(row["raw_result"])
    if (
        row["timed_out"]
        or row["exit_code"] != 0
        or result != (row["outcome"], game["result"])
    ):
        raise ValueError(f"{slot} fault or unconfirmed outcome")
    if row["outcome"] == "Tie" and game["end"] < limit:
        raise ValueError(f"{slot} unexpected early tie")
    return {
        "matchup": "v".join(races),
        "starts": [game["bases"][i][1:] for i in ("1", "2")],
        "outcome": "capped" if row["outcome"] == "Tie" else row["outcome"],
        "loops": game["end"],
        "controller_loops": row["game_steps"],
        "rust_exit_verified": confirmed,
        "before_rust_worker_loss": before_worker_loss(game),
        "rust": score(game["kills"], 1),
        "racket": score(game["kills"], 2),
        "mean_step_ms": [row["bot1_avg_step_ms"], row["bot2_avg_step_ms"]],
        "replay": str(path),
        "replay_sha256": sha256(path),
    }


def review(folder, *, candidate=None):
    root = folder.parents[1]
    staged = json.loads((root / "comparison_manifest.json").read_text())
    results = json.loads((folder / "results.json").read_text())
    schedule = root / "matches.json"
    if (
        results["mothman_mode"] != "zip"
        or set(staged["slots"]) != SLOTS
        or sha256(schedule) != staged["matches_sha256"]
        or sha256(root / staged["map"]["path"]) != staged["map"]["sha256"]
    ):
        raise ValueError("staged inputs differ")
    tasks = json.loads(schedule.read_text())
    rows = results["matches"]
    if staged.get("candidate") != candidate or (
        candidate is not None and candidate not in SLOTS
    ):
        raise ValueError("different candidate or comparison mode")
    if candidate is None:
        expected = {(slot, slot + "2") for slot in SLOTS}
    else:
        expected = {(candidate, slot + "2") for slot in SLOTS - {"Mothman-X"}}
    if (
        len(rows) != len(expected)
        or len(tasks) != len(expected)
        or {(r["bot1"], r["bot2"]) for r in rows} != expected
        or {(t["bot"], t["opponent"]) for t in tasks} != expected
    ):
        if candidate is None:
            raise ValueError("expected exactly one game for each v1 slot")
        raise ValueError("expected one game against each fixed v2 race")
    games = {}
    for row in rows:
        slot, opponent = row["bot1"], row["bot2"]
        task = next(t for t in tasks if t["opponent"] == opponent)
        spec = staged["slots"][slot]
        control = staged["slots"][opponent[:-1]]
        if (
            any(task[k] != row[k] for k in ("map", "random_seed"))
            or sha256(root / spec["rust_archive"]) != spec["rust_archive_sha256"]
            or hashlib.md5(
                (root / control["racket_archive"]).read_bytes(), usedforsecurity=False
            ).hexdigest()
            != control["racket_archive_md5"]
        ):
            raise ValueError(f"{slot} vs {opponent} archive or schedule mismatch")
        key = slot if candidate is None else opponent
        games[key] = review_match(row, folder, results["max_game_time"])
    if candidate is not None and (
        results["concurrency"] != len(expected)
        or not all(g["rust_exit_verified"] for g in games.values())
    ):
        raise ValueError("expected three parallel games with verified Rust exits")
    return {
        **({"candidate": candidate} if candidate is not None else {}),
        "release": staged["release_snapshot"],
        "matchplay_sha256": staged["matchplay_sha256"],
        "concurrency": results["concurrency"],
        "games": games,
    }


def paired_game(before, after, games):
    """Keep different Random draws and starts visible but out of the paired totals."""
    result = {"outcomes": [before["outcome"], after["outcome"]]}
    differences = [k for k in ("matchup", "starts") if before[k] != after[k]]
    if not before.get("rust_exit_verified") or not after.get("rust_exit_verified"):
        differences.append("unverified Rust exit")
    if differences:
        return result | {"unmatched": differences}
    if any(games[0][k] != games[1][k] for k in ("patch", "build")):
        raise ValueError("different SC2 versions")
    end = min(g["end"] for g in games)
    first = min(
        (
            r[0]
            for game in games
            for r in game["kills"]
            if r[1] == 1 and r[2] in WORKERS
        ),
        default=end + 1,
    )

    def window(through):
        sides = []
        for game in games:
            deaths = [r for r in game["kills"] if r[0] <= through]
            ours, theirs = (score(deaths, side) for side in (1, 2))
            sides.append(
                {
                    "known_net_trade": theirs["known_value"] - ours["known_value"],
                    "rust": ours,
                    "racket": theirs,
                }
            )
        return {
            "through": through,
            "before": sides[0],
            "after": sides[1],
            "change": sides[1]["known_net_trade"] - sides[0]["known_net_trade"],
        }

    return result | {
        "before_first_rust_worker_loss": window(first - 1),
        "drill_clock": window(min(end, 11200)),
        "shared_end": window(end),
    }


def compare_rounds(previous, current):
    reports = [review(p) for p in (previous, current)]
    roots = [p.parents[1] for p in (previous, current)]
    old, new = [
        json.loads((p / "comparison_manifest.json").read_bytes()) for p in roots
    ]
    limits = [
        json.loads((p / "results.json").read_bytes())["max_game_time"]
        for p in (previous, current)
    ]
    if (
        any(old[k] != new[k] for k in ("matches_sha256", "map", "release_snapshot"))
        or old["matchplay_sha256"] == new["matchplay_sha256"]
        or limits[0] != limits[1]
        or reports[0]["concurrency"] != reports[1]["concurrency"]
    ):
        raise ValueError(
            "expected different builds with the same schedule, controls and clock"
        )
    pairs = {}
    for slot in sorted(SLOTS):
        configs = []
        for root, manifest in zip(roots, (old, new), strict=True):
            spec = manifest["slots"][slot]
            config = spec["rust_dry_run"].copy()
            digest = config.pop("matchplay_sha256")
            with zipfile.ZipFile(root / spec["rust_archive"]) as archive:
                if (
                    digest != manifest["matchplay_sha256"]
                    or hashlib.sha256(archive.read("matchplay")).hexdigest() != digest
                ):
                    raise ValueError(f"{slot} runtime differs from manifest")
            configs.append((spec["racket_archive_md5"], config))
        if configs[0] != configs[1]:
            raise ValueError(f"{slot} control or launch options differ")
        sides = [report["games"][slot] for report in reports]
        games = []
        for side in sides:
            path = Path(side["replay"])
            if sha256(path) != side["replay_sha256"]:
                raise ValueError("replay changed during comparison")
            games.append(parse_losses(path))
        pairs[slot] = paired_game(*sides, games)
    return {"before": reports[0], "after": reports[1], "pairs": pairs}


def require_four_exits(report):
    if report["concurrency"] != len(SLOTS) or set(report["games"]) != SLOTS:
        raise ValueError("expected a parallel four-slot round")
    missing = sorted(
        k for k, game in report["games"].items() if not game["rust_exit_verified"]
    )
    if missing:
        raise ValueError("unverified Rust exit for " + ", ".join(missing))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    options = parser.add_mutually_exclusive_group()
    options.add_argument("--candidate", choices=sorted(SLOTS))
    options.add_argument("--baseline", type=Path)
    options.add_argument("--require-four-exits", action="store_true")
    args = parser.parse_args()
    run = args.run.resolve()
    result = (
        compare_rounds(args.baseline.resolve(), run)
        if args.baseline
        else review(run, candidate=args.candidate)
    )
    print(json.dumps(result, indent=2))
    if args.require_four_exits:
        try:
            require_four_exits(result)
        except ValueError as error:
            parser.exit(1, f"{error}\n")
