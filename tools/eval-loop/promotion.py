"""Read completed, independent external ladder comparisons for one frozen pair."""

import json
import math
from collections import Counter
from pathlib import Path

from ladder_worker import reviewed_pairs
from loop import compare, read, require, sha
from progress import ARMS, LADDER

RACES = ("Protoss", "Terran", "Zerg")
ENTRIES = tuple("Mothman-" + r + "2" for r in "PTZX")
SIGN_ALPHA = 0.05
FIXTURE = ("bot1", "bot2", "map", "random_seed")


def _games(folder, snapshots):
    job = read(folder / "job.json")
    require(all(job[k] == v for k, v in snapshots.items()), "job mismatch")
    docs = {arm: read(folder / arm / "summary.json") for arm in ARMS}
    workers = [d["ladder_worker"] for d in docs.values()]
    for arm, doc in docs.items():
        worker = doc["ladder_worker"]
        require(
            doc["run_id"] == "ladder"
            and doc["mothman_mode"] == "source"
            and Path(worker["snapshot"]).name == doc["repo_commit"] == snapshots[arm]
            and Path(worker["baseline_snapshot"]).name == snapshots["baseline"]
            and worker["snapshot_metadata"]["rev_id"] == snapshots[arm],
            "different snapshot",
        )
    for k in ("asset_pins", "manifest_sha256", "effective_manifest_sha256"):
        require(workers[0][k] and workers[0][k] == workers[1][k], "mismatched assets")
    # Honor archived command audits and original exclusions, then independently
    # recheck both observed starts, rolls, timeouts and scores from arm records.
    reviewed = reviewed_pairs(folder, read(folder / "comparison.json"), docs)
    accepted = {tuple(p["fixture"]) for p in reviewed["pairs"]}
    fresh = compare(*docs.values(), read(folder / "fixtures.json"))
    rows = [
        {tuple(r[k] for k in FIXTURE): r for r in d["matches"]} for d in docs.values()
    ]
    pins = workers[0]["asset_pins"]
    for pair in fresh["pairs"]:
        key = pair["fixture"]
        a, b = [index[key] for index in rows]
        race = pair["race"]
        if (
            key not in accepted
            or a["bot1"] not in ENTRIES
            or a["bot1"][8] not in ("X", race[0])
            or a["bot2"].lower().startswith("mothman-")
            or any(
                r.get("bot1_cheese_mode")
                or r.get("bot1_cheese_profile")
                or r["our_telemetry"].get("cheese_mode") is not False
                or r["our_telemetry"].get("bot_name") != r["bot1"]
                for r in (a, b)
            )
            or race not in RACES
            or a["bot2"] == a["bot1"]
            or any(a["bot2"] in w["baseline_zip_pins"] for w in workers)
            or not pins["opponents"].get(a["bot2"])
            or not pins["maps"].get(a["map"])
            or any(
                a.get(k) != b.get(k)
                for k in (
                    "bot1_race",
                    "bot2_type",
                    "bot1_cheese_mode",
                    "bot1_cheese_profile",
                )
            )
            or a["bot1_race"] not in (race, race[0], "R", "Random")
            or a["bot2_race"] not in (*RACES, "P", "T", "Z", "R", "Random")
            or type(a["random_seed"]) is not int
            or a["random_seed"] <= 0
            or a["p1_start_xy"] == a["p2_start_xy"]
            or any(
                len(xy) != 2 or not all(math.isfinite(n) for n in xy)
                for xy in (a["p1_start_xy"], a["p2_start_xy"])
            )
            or any(
                r["our_telemetry"].get("status") != "MATCH_COMPLETED"
                or not r["our_telemetry"].get("commands_sent", 0) > 0
                or r.get("command_error")
                or r.get("timed_out") is not False
                for r in (a, b)
            )
        ):
            continue
        replays = [Path(r["replay_path"]) for r in (a, b)]
        if all(p.is_file() and p.stat().st_size for p in replays):
            yield key, race, pair["delta"], {sha(p) for p in replays}


def _stats(scores):
    return {
        "pairs": len(scores),
        "gained": sum(d > 0 for d in scores),
        "lost": sum(d < 0 for d in scores),
        "delta": sum(scores) / len(scores) if scores else None,
    }


def sign_tail(gained, lost):
    """One-sided exact sign test on pairs with a change in score."""
    n = gained + lost
    return sum(math.comb(n, i) for i in range(gained, n + 1)) / (2**n)


def evaluate(
    runtime: Path,
    candidate: str,
    baseline: str,
    *,
    min_pairs=24,
    min_per_race=4,
    max_race_loss=0.05,
    alpha=SIGN_ALPHA,
    limit=None,
    min_per_entry=0,
    include_fixtures=False,
) -> dict:
    """Score changes are in points per game. The sign test is a fixed-look
    diagnostic, not a sequential confidence guarantee under repeated polling.
    """
    require(
        min_pairs >= 1
        and min_per_race >= 1
        and 0 <= max_race_loss < 1
        and 0 < alpha < 1,
        "invalid promotion thresholds",
    )
    snapshots = {"candidate": candidate, "baseline": baseline}
    reasons = []
    if not candidate or not baseline or candidate == baseline:
        reasons.append("Need distinct frozen snapshots")
    excluded = Counter()
    runs, seen, replays = set(), set(), set()
    sample = []
    scores = {race: [] for race in RACES}
    try:
        lines = (runtime / "events.jsonl").read_text().splitlines()
    except OSError:
        lines = []
        reasons.append("No readable ladder event log")
    for line in lines:
        if limit is not None and len(seen) >= limit:
            break
        try:
            event = json.loads(line)
            if (
                event.get("event") != "completed"
                or event.get("exit_code") != 0
                or event.get("lane") not in LADDER
                or any(event.get(k) != v for k, v in snapshots.items())
            ):
                continue
            folder = Path(event["path"]).resolve()
            if folder.parent != (runtime / "runs").resolve() or folder in runs:
                continue
            runs.add(folder)
            games = list(_games(folder, dict(snapshots, lane=event["lane"])))
            excluded["invalid_pairs"] += len(
                read(folder / "fixtures.json")["matches"]
            ) - len(games)
        except (
            KeyError,
            TypeError,
            ValueError,
            AttributeError,
            OSError,
            IndexError,
            OverflowError,
        ):
            excluded["unreadable_or_mismatched"] += 1
            continue
        for key, race, delta, digests in games:
            if limit is not None and len(seen) >= limit:
                break
            if key in seen or len(digests) != 2 or replays & digests:
                excluded["duplicates"] += 1
                continue
            seen.add(key)
            replays.update(digests)
            scores[race].append(delta)
            sample.append([key[0], race, delta])
    by_entry = {
        entry: _stats([d for name, _, d in sample if name == entry])
        for entry in ENTRIES
    }
    if min_per_entry:
        for name, stats in by_entry.items():
            if stats["pairs"] < min_per_entry:
                reasons.append(f"Need {min_per_entry} matched pairs for {name}")
            elif stats["delta"] < -max_race_loss:
                reasons.append(f"{name} regressed by {-stats['delta']:.1%}")
    by_race = {race: _stats(ds) for race, ds in scores.items()}
    overall = _stats([d for ds in scores.values() for d in ds])
    if overall["pairs"] < min_pairs:
        reasons.append(f"Need {min_pairs} matched external pairs")
    for race, stats in by_race.items():
        if stats["pairs"] < min_per_race:
            reasons.append(f"Need {min_per_race} matched pairs for {race}")
        if stats["pairs"] and stats["delta"] < -max_race_loss:
            reasons.append(f"{race} regressed by {-stats['delta']:.1%}")
    # One-sided exact sign test on discordant pairs only. Also require
    # positive mean points because a draw changes the score by half a point.
    p = sign_tail(overall["gained"], overall["lost"])
    if p > alpha or (overall["delta"] or 0) <= 0:
        reasons.append("Insufficient evidence of paired superiority")
    return dict(
        eligible=not reasons,
        reasons=reasons,
        **snapshots,
        **overall,
        by_race=by_race,
        by_entry=by_entry,
        sample=sample,
        p_value=p,
        excluded=dict(excluded),
        runs=len(runs),
        **({"fixtures": sorted(seen)} if include_fixtures else {}),
    )
