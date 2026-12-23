"""Check one local four-slot Rust vs Racket round against its staging manifest and replays."""

import argparse
import hashlib
import json
import math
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


def confirmed_clock(row, path, game):
    end = game["end"]
    if row["game_steps"] == end:
        return True
    # A terminal controller tick can follow the final game observation.
    # Only accept that exact offset with independent player evidence.
    result = {"Win": "Victory", "Loss": "Defeat"}.get(row["outcome"])
    if row["game_steps"] != end + 1 or not result or not row.get("our_log_path"):
        return False
    log = Path(row["our_log_path"]).resolve()
    expected = path.parent.parent / "logs" / f"{path.stem}_{row['bot1']}.log"
    if log != expected or not log.is_file():
        return False
    report = json.loads(log.read_text())
    return (
        isinstance(report, dict)
        and report.get("end_tick") == end
        and report.get("result") == result
        and report.get("player_id") == 1
        and report.get("race")
        == {"P": "Protoss", "T": "Terran", "Z": "Zerg"}.get(game["bases"]["1"][0])
    )


def review_match(row, folder, limit):
    path = Path(row["replay_path"]).resolve()
    if not path.is_relative_to((folder / "replays").resolve()):
        raise ValueError("replay outside this run")
    game = parse_losses(path)
    slot = row["bot1"]
    if (
        game["names"] != [slot, row["bot2"]]
        or not confirmed_clock(row, path, game)
        or game["map"].replace(" ", "") != row["map"].replace(" ", "")
        or check_commands(path)
    ):
        raise ValueError(f"{slot} replay or participation mismatch")
    races = [game["bases"][i][0] for i in ("1", "2")]
    if any(r not in ("P", "T", "Z") or slot[-1] not in ("X", r) for r in races):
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
        "before_rust_worker_loss": before_worker_loss(game),
        "rust": score(game["kills"], 1),
        "racket": score(game["kills"], 2),
        "mean_step_ms": [row["bot1_avg_step_ms"], row["bot2_avg_step_ms"]],
        "replay": str(path),
        "replay_sha256": sha256(path),
    }


def review(folder):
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
    if (
        len(rows) != 4
        or len(tasks) != 4
        or {r["bot1"] for r in rows} != SLOTS
        or {t["bot"] for t in tasks} != SLOTS
    ):
        raise ValueError("expected exactly one game for each v1 slot")
    games = {}
    for row in rows:
        slot = row["bot1"]
        task = next(t for t in tasks if t["bot"] == slot)
        spec = staged["slots"][slot]
        if (
            row["bot2"] != slot + "2"
            or task["opponent"] != row["bot2"]
            or any(task[k] != row[k] for k in ("map", "random_seed"))
            or sha256(root / spec["rust_archive"]) != spec["rust_archive_sha256"]
            or hashlib.md5(
                (root / spec["racket_archive"]).read_bytes(), usedforsecurity=False
            ).hexdigest()
            != spec["racket_archive_md5"]
        ):
            raise ValueError(f"{slot} archive or schedule mismatch")
        games[slot] = review_match(row, folder, results["max_game_time"])
    return {
        "release": staged["release_snapshot"],
        "matchplay_sha256": staged["matchplay_sha256"],
        "concurrency": results["concurrency"],
        "games": games,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    print(json.dumps(review(parser.parse_args().run.resolve()), indent=2))
