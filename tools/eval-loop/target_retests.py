"""Repeat a subset of a completed target batch and audit the observed starts."""

from pathlib import Path

from drill_worker import DEFAULT_IMAGE, prepare, scenario_digest, valid_start
from loop import digest, read, require, sha
from tactics import METRICS, summarize


def duel_seed(lane, number):
    return int(digest([lane, number, "sc2-duel"])[:8], 16) or 1


def previous_target(runtime, number):
    """Use only the immediately preceding success, even after a failed retry."""
    job = read(runtime / "status.json")["jobs"]["target"]
    require(job["count"] == number, "target counter changed")
    prior = Path(job["latest"]).resolve()
    require(prior.parent == (runtime / "runs").resolve(), "unexpected target path")
    meta = read(prior / "job.json")
    require(meta["lane"] == "target" and meta["number"] == number - 1, "wrong target")
    return prior


def verified_reports(run, meta):
    paths = {}
    pins = {}
    for arm in ("baseline", "candidate"):
        manifest = read(run / arm / "manifest.json")
        path = run / arm / "arena.json"
        require(manifest["selection"] == "targeted", "wrong selection")
        require(manifest["status"] == "complete", "incomplete " + arm)
        require(manifest["report_sha256"] == sha(path), "changed " + arm)
        require(read(path)["rev_id"] == meta[arm], "wrong " + arm)
        paths[arm] = path
        pins[arm] = manifest
    require(
        pins["candidate"]["paired_reference_sha256"]
        == pins["baseline"]["report_sha256"],
        "different reference",
    )
    return paths


def plan_retest(prior, number, base, candidate, arena, plan, *, ids=None):
    meta = read(prior / "job.json")
    require(meta["baseline"] == base.name, "control changed")
    require(meta["candidate"] != candidate.name, "same candidate")
    paths = verified_reports(prior, meta)
    previous = read(paths["candidate"])
    catalog = candidate / "tools/arena-scenarios.json"
    manifest, selected, _ = prepare(
        candidate,
        arena,
        plan / "shards.json",
        catalog,
        0,
        DEFAULT_IMAGE,
        ids or plan / "drills.json",
    )
    for key in ("runner_sha256", "catalog_sha256", "opponent_mode"):
        require(previous[key] == manifest[key], "changed " + key)
    seed = duel_seed("target", number - 1)
    matched = {
        row["id"]
        for row in summarize(paths["candidate"], paths["baseline"])
        if row["delta"] is not None
    }
    starts = {}
    for row in previous["scenarios"]:
        sid = row["id"]
        if sid not in selected or sid not in matched:
            continue
        if row.get("scenario_sha256") != scenario_digest(manifest, selected[sid]):
            continue
        if row.get("duel_seed") == seed and valid_start(row.get("p1_start_xy")):
            starts[sid] = row["p1_start_xy"]
    require(starts, "no comparable shared drills")
    return {
        "previous": str(prior),
        "reports": {arm: sha(path) for arm, path in paths.items()},
        "seed": seed,
        "starts": starts,
    }


def compare_retest(plan, run, current):
    """Check all four observations. Keep the usual promotion comparison separate."""
    prior = Path(plan["previous"])
    old = verified_reports(prior, read(prior / "job.json"))
    new = verified_reports(run, read(run / "job.json"))
    by_arm = {}
    metrics = {}
    for phase, path in (("previous", old["candidate"]), ("current", new["candidate"])):
        metrics[phase] = {
            r["id"]: {k: r[k] for k in (*METRICS, "minerals_gathered") if k in r}
            for r in read(path)["scenarios"]
        }
    for arm in old:
        require(sha(old[arm]) == plan["reports"][arm], "retest reference changed")
        by_arm[arm] = {r["id"]: r for r in summarize(new[arm], old[arm])}
    paired = {r["id"]: r for r in current}
    rows = []
    for sid in sorted(plan["starts"]):
        candidate = by_arm["candidate"][sid]
        control = by_arm["baseline"][sid]
        reasons = [
            f"{name} {r['comparison']}"
            for name, r in (
                ("current pair", paired[sid]),
                ("candidate", candidate),
                ("control", control),
            )
            if r["delta"] is None
        ]
        rows.append(
            {
                "id": sid,
                "previous": candidate["baseline_result"],
                "current": candidate["result"],
                "delta": None if reasons else candidate["delta"],
                "metrics": {} if reasons else {k: v[sid] for k, v in metrics.items()},
                "control_delta": None if reasons else control["delta"],
                "excluded": reasons,
            }
        )
    return {
        "previous": str(prior),
        "previous_candidate": read(prior / "job.json")["candidate"],
        "candidate": read(run / "job.json")["candidate"],
        "matched": sum(r["delta"] is not None for r in rows),
        "control_changes": sum(r["control_delta"] not in (None, 0) for r in rows),
        "rows": rows,
    }
