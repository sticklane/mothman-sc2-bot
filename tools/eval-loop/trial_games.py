"""Replay the regular external rotation against two fixed release snapshots."""

import json
import re
import time
from datetime import UTC, datetime

from loop import digest, read, require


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


def after_external(source, snapshots, run_pair):
    release = source.parent.parent / "release"
    config = release / "trial.json"
    if release.is_symlink() or not config.is_file() or config.is_symlink():
        return
    trial = read(config)
    if trial.get("active") is not True:
        return
    require(
        re.fullmatch(r"[0-9]+-(external|screen)", source.name)
        and not source.is_symlink(),
        "invalid external trial source",
    )
    original = read(source / "job.json")
    require(
        original["lane"] in ("external", "screen")
        and source.name.endswith("-" + original["lane"])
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

    previous = evaluate(
        trials, trial["candidate"], trial["baseline"], include_fixtures=True
    )
    fixtures = challenger_fixtures(fixtures, previous["fixtures"])
    if not fixtures["matches"]:
        return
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
