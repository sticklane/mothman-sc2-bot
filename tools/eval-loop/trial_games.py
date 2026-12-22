"""Run paired external fixtures against two fixed release snapshots."""

import fcntl
import json
import re
import time
from collections import Counter
from datetime import UTC, datetime
from pathlib import Path

from loop import digest, read, require

LEGACY_COVERAGE = "coverage-v1"
COVERAGE = "coverage-v2"
TARGET_ELO = 1700
ORIGINAL_LANES = ("external", "screen")
TRIAL_LANES = (*ORIGINAL_LANES, "attack", "defense")


def trial_lanes(trial):
    # Only coverage-v2 can borrow a self-play slot. Its fixture selection
    # depends entirely on the frozen external pool and prior attempts.
    return TRIAL_LANES if trial.get("sampling") == COVERAGE else ORIGINAL_LANES


def frozen(root, name):
    require(
        isinstance(name, str) and re.fullmatch(r"candidate-[0-9a-f]{20}", name),
        "invalid trial snapshot name",
    )
    snap = root / name
    require(
        snap.is_dir() and not snap.is_symlink(), "missing or redirected trial snapshot"
    )
    require(
        not any(
            (snap / field).is_symlink()
            for field in ("identity.json", ".snapshot_meta.json", ".ready")
        ),
        "redirected trial evidence",
    )
    identity = read(snap / "identity.json")
    metadata = read(snap / ".snapshot_meta.json")
    key = digest(identity)
    require(
        identity
        and isinstance(identity, dict)
        and name == "candidate-" + key[:20]
        and metadata["rev_id"] == name
        and metadata["source_sha256"] == key,
        "trial snapshot identity mismatch",
    )
    # arena_pair also rehashes the actual inputs before compiling or launching.
    return snap


def challenger_fixtures(fixtures, completed=()):
    """Use the same opponent, starting conditions and map for both standard builds."""
    matches = []
    seen = set(completed)
    for row in fixtures["matches"]:
        match = re.fullmatch(r"Mothman-([PTZX])(?:2|C)?", row["bot"])
        if not match or row["opponent"].lower().startswith("mothman-"):
            continue
        name = "Mothman-" + match[1] + "2"
        key = name, row["opponent"], row["map"], row["random_seed"]
        if key in seen:
            continue
        seen.add(key)
        # The ordinary rotation still plays cheese in its own games. Both
        # trial arms play the standard profile under the exact v2 identity.
        matches.append(
            {**row, "bot": name, "cheese_profile": "", "cohort": "challenger"}
        )
    return {"game_minutes": fixtures["game_minutes"], "matches": matches}


def reserve_fixtures(runtime, original):
    """Use only the parent plan's external pool and its matching policy."""
    if not original.get("plan"):
        return []
    path = Path(original["plan"])
    if path.parent != runtime / "plans" or path.is_symlink():
        return []
    try:
        details = read(path / "details.json")
        policy = read(runtime.parent / "policy.json")
        if digest(policy) != details["policy"]:
            return []
        rows = read(path / "external.json")["matches"]
        replacements = policy.get("map_replacements", {})
        reserve = []
        for row in rows:
            opponent, mp = row["opponent"], row["map"]
            target = replacements.get(opponent, {}).get(mp, mp)
            if (
                re.fullmatch(r"Mothman-[PTZX]2", row["bot"])
                and row.get("p1_mode") == "source"
                and row.get("p2_mode", "zip") == "zip"
                and not row.get("p2_cheese_profile")
                and opponent not in policy["confirmation_opponents"]
                and all(
                    m in details["maps"] and m not in policy["confirmation_maps"]
                    for m in (mp, target)
                )
            ):
                reserve.append(dict(row, map=target))
        return reserve
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        return []  # Missing optional plan inputs leave the regular games intact.


def trial_batch(fixtures, completed, reserve, sample):
    """Fill up to one screen. Choose by coverage, without looking at results."""
    accepted = {tuple(key) for key in completed}
    scheduled = challenger_fixtures(fixtures, accepted)
    matches = scheduled["matches"]
    limit = max(0, min(12, sample - len(accepted)))
    if len(matches) == limit:
        return scheduled
    if len(matches) > limit:
        pool, matches = matches, []
    else:
        occupied = accepted | {
            (r["bot"], r["opponent"], r["map"], r["random_seed"]) for r in matches
        }
        pool = challenger_fixtures(dict(fixtures, matches=reserve), occupied)["matches"]
    entries = Counter(key[0] for key in accepted)
    opponents = Counter(key[1] for key in accepted)
    entries.update(row["bot"] for row in matches)
    opponents.update(row["opponent"] for row in matches)
    while pool and len(matches) < limit:
        # Stable ties follow the planned rotation, including a partial last batch.
        row = min(pool, key=lambda r: (entries[r["bot"]], opponents[r["opponent"]]))
        pool.remove(row)
        matches.append(row)
        entries[row["bot"]] += 1
        opponents[row["opponent"]] += 1
    return dict(scheduled, matches=matches)


def coverage_batch(runtime, original, trial, completed, sample):
    """Sample only the plan's standard v2 pool, never result-selected rematches."""
    sampling = trial["sampling"]
    require(sampling in (LEGACY_COVERAGE, COVERAGE), "unknown trial sampling policy")
    limit = 12 if sampling == LEGACY_COVERAGE else 24
    reserve = reserve_fixtures(runtime, original)
    require(reserve, "trial needs a matching external plan and policy")
    details = read(Path(original["plan"]) / "details.json")
    roster = {r["name"]: r for r in read(runtime.parents[1] / "bots/roster.json")}
    require(digest(roster) == details["roster"], "trial roster changed since planning")

    def key(row):
        return tuple(row[k] for k in ("bot", "opponent", "map", "random_seed"))

    # Prefer untried starts to repeatedly scheduling a censored game. Never
    # inspect scores, winning arms or the parent rotation's recheck choices.
    attempts = Counter()
    for path in (runtime / "release/trials/runs").glob("*/job.json"):
        manifest = path.with_name("fixtures.json")
        if manifest.is_file():
            job = read(path)
            if all(job[arm] == trial[arm] for arm in ("baseline", "candidate")):
                attempts.update(key(row) for row in read(manifest)["matches"])

    accepted = {tuple(k) for k in completed}
    pool = challenger_fixtures(
        {
            "game_minutes": 45,
            "matches": [r for r in reserve if not r.get("cheese_profile")],
        },
        accepted,
    )["matches"]
    entries, opponents, matchups, strengths, maps = (Counter() for _ in range(5))
    batch = Counter()

    def count(bot, opponent, arena, _seed):
        foe = roster[opponent]
        entries[bot] += 1
        opponents[opponent] += 1
        matchups[bot, foe["race"]] += 1
        strengths[bot, foe["elo"] >= TARGET_ELO] += 1
        maps[bot, arena] += 1

    def rank(row):
        # Count declared Random separately. A roll is unknown before launch.
        # Equal ranks keep the original order in the external plan.
        bot, opponent, arena, _ = key(row)
        foe = roster[opponent]
        return (
            attempts[key(row)],
            entries[bot],
            batch[opponent],
            opponents[opponent],
            matchups[bot, foe["race"]],
            strengths[bot, foe["elo"] >= TARGET_ELO],
            maps[bot, arena],
            abs(foe["elo"] - TARGET_ELO),
        )

    for fixture in accepted:
        count(*fixture)
    matches = []
    while pool and len(matches) < min(limit, sample - len(accepted)):
        # Queue two rotations together. Only the within-rotation preference
        # for distinct opponents resets. Keep all other exposure counts.
        if len(matches) == 12:
            batch.clear()
        row = min(pool, key=rank)
        pool.remove(row)
        matches.append(row)
        count(*key(row))
        batch[row["opponent"]] += 1
    return {"matches": matches, "sampling": sampling, "roster": details["roster"]}


def after_external(source, snapshots, run_pair):
    release = source.parent.parent / "release"
    config = release / "trial.json"
    if release.is_symlink() or not config.is_file() or config.is_symlink():
        return
    if read(config).get("active") is not True:
        return
    # The publisher holds this lock while selecting a candidate. Claim the
    # fixtures against that same revision, then release it before launching SC2.
    with (release / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        claim = claim_fixtures(source, snapshots, release)
    if claim is None:
        return
    run_trial(release, run_pair, *claim)


def claim_fixtures(source, snapshots, release):
    trial = read(release / "trial.json")
    if trial.get("active") is not True:
        return
    stamp, _, lane = source.name.partition("-")
    require(
        re.fullmatch(r"[0-9]+", stamp) and lane in TRIAL_LANES and not source.is_symlink(),
        "invalid external trial source",
    )
    if lane not in trial_lanes(trial):
        return
    original = read(source / "job.json")
    require(
        original["lane"] == lane
        and (source / "comparison.json").is_file(),
        "unfinished external source",
    )
    snaps = [(arm, frozen(snapshots, trial[arm])) for arm in ("baseline", "candidate")]
    require(
        trial["baseline"] != trial["candidate"], "trial requires distinct snapshots"
    )
    fixtures = read(source / "fixtures.json")
    require(
        fixtures["matches"] and fixtures["game_minutes"] == 30,
        "invalid external fixtures",
    )
    trials = release / "trials"
    require(
        not any(
            p.is_symlink() for p in (trials, trials / "runs", trials / "events.jsonl")
        ),
        "redirected trial output",
    )
    # Screening and external schedules overlap. Skip only pairs already
    # accepted for these two snapshots. Failed or invalid games may retry.
    from promotion import evaluate
    from rollout import SAMPLE

    previous = evaluate(
        trials, trial["candidate"], trial["baseline"], include_fixtures=True
    )
    if "sampling" in trial:
        fixtures = coverage_batch(
            source.parent.parent, original, trial, previous["fixtures"], SAMPLE
        )
    else:
        # Keep the sampling rule fixed for trials already in flight.
        fixtures = trial_batch(
            fixtures,
            previous["fixtures"],
            reserve_fixtures(source.parent.parent, original),
            SAMPLE,
        )
    if not fixtures["matches"]:
        return
    # Give both frozen builds the confirmation window. Leave the source
    # schedule and all previously recorded comparisons at their original limits.
    fixtures["game_minutes"] = 45
    # Claim the rotation's unique timestamp only once. Each subsequent job
    # brings its own selected opponents, maps, seeds and Random start pairing.
    folder = trials / "runs" / source.name
    try:
        folder.mkdir(parents=True)
    except FileExistsError:
        return
    job = {
        "lane": "external",
        "path": str(folder.resolve()),
        "start": time.time(),
        "baseline": trial["baseline"],
        "candidate": trial["candidate"],
        "number": original["number"],
        "source": str(source.resolve()),
        "revision": trial["candidate"],
    }
    (folder / "job.json").write_text(json.dumps(job, indent=2) + "\n")

    return job, snaps, folder, fixtures


def run_trial(release, run_pair, job, snaps, folder, fixtures):
    trials = release / "trials"

    def record(event, code):
        with (trials / "events.jsonl").open("a") as log:
            log.write(
                json.dumps(
                    {
                        **job,
                        "event": event,
                        "exit_code": code,
                        "time": datetime.now(UTC).isoformat(timespec="seconds"),
                    }
                )
                + "\n"
            )

    try:
        run_pair(
            "external", snaps, folder, job["number"], None, trial_fixtures=fixtures
        )
        require(
            (folder / "comparison.json").is_file()
            and all((folder / arm / "summary.json").is_file() for arm, _ in snaps),
            "incomplete trial artifacts",
        )
    except Exception:
        record("failed", 1)
        raise
    record("completed", 0)
    from rollout import after_batch

    after_batch(release)
