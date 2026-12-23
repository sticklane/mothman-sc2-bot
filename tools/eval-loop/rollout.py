"""Keep one reference and one challenger fixed while ordinary development continues."""

import fcntl
import json
import math
import re
import sys
from pathlib import Path

import arena_release as release
import ladder_exposure
import promotion
from freeze import ROOT, freeze, index
from loop import read, require
from scorecard import utc_time
from trial_games import COVERAGE

# Only the full fixed sample can qualify. A partial sample can rule out a pass.
SAMPLE = 48
TRIAL_NAMES = {name + "2" for name in release.BASE}


def decision(state, trial, reference):
    live = ladder_exposure.evaluate(state.parent)
    local = promotion.evaluate(
        state / "trials",
        trial["candidate"],
        trial["baseline"],
        min_pairs=SAMPLE,
        limit=SAMPLE,
        min_per_entry=4,
    )
    reasons = local["reasons"] + live["reasons"]
    if any(
        utc_time(live["uploads"].get(name)) != utc_time(reference["uploads"][name])
        for name in release.NAMES
    ):
        reasons.append("Live entries changed during testing. Reconcile the reference.")
    if trial["baseline"] != reference["snapshot"]:
        reasons.append("Reference snapshot changed")
    # Each additional gain can only decrease the upper tail. A loss can
    # only increase it, and a tie leaves it unchanged. Never project over
    # unreadable runs that could later change the set of accepted pairs.
    remaining = SAMPLE - local["pairs"]
    bound = None
    if (
        trial.get("active")
        and 0 < remaining < SAMPLE
        and not local["excluded"].get("unreadable_or_mismatched")
    ):
        best = promotion.sign_tail(local["gained"] + remaining, local["lost"])
        if best > promotion.SIGN_ALPHA:
            bound = best
            reasons.insert(
                0,
                f"Stopped. The challenger cannot pass even with gains in all "
                f"remaining pairs (best possible p = {best:.4f}).",
            )
    return {
        "local": local,
        "exposure": live,
        "reasons": reasons,
        "eligible": not reasons,
        **({"best_case_p_value": bound} if bound is not None else {}),
    }


def record(state, trial, reference):
    report = decision(state, trial, reference)
    local = report["local"]
    if "best_case_p_value" in report:
        trial.update(active=False, qualified=False)
        release.save(state / "trial.json", trial)
    elif local["pairs"] >= SAMPLE:
        trial.update(active=False, qualified=local["eligible"])
        release.save(state / "trial.json", trial)
    release.save(state / "decision.json", dict(**report, trial=trial, at=release.now()))
    return report


def practice_remaining(state):
    path = state.parent / "status.json"
    if not path.is_file():
        return ""
    status = read(path)
    if not status.get("drills_first") or not status.get("drill_floor_seconds"):
        return ""
    seconds = status["drill_floor_seconds"] - status.get("practice_seconds", 0)
    if seconds <= 0:
        return ""
    hours, minutes = divmod(math.ceil(seconds / 60), 60)
    return f" Another {hours}h {minutes}m of drill time is required before the next match batch."


def trial_progress(state, trial, local):
    slots = "screening or external"
    if trial.get("sampling") == COVERAGE:
        slots = "screening, external, attack or defense"
    return (
        f"Build {trial['head'][:12]} · {local['pairs']}/{SAMPLE} verified pairs · "
        f"{local['gained']} improved and {local['lost']} worsened. "
        f"Paired games run after {slots} batches.{practice_remaining(state)}"
    )


def after_batch(state):
    """A timer check and a worker completion must never replace each other's state."""
    with (state / "lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        if not (state / "reference.json").exists():
            return
        trial = read(state / "trial.json")
        if not trial.get("active"):
            return
        report = record(state, trial, read(state / "reference.json"))
        local = report["local"]
        message = (
            f"Paired SC2 games · {local['pairs']}/{SAMPLE} complete · "
            f"{local['gained']} improved and {local['lost']} worsened. "
        )
        if local["pairs"] < SAMPLE and trial["active"]:
            message = trial_progress(state, trial, local)
        elif report["reasons"]:
            message += report["reasons"][0]
        else:
            message += "Ready for v2 package checks."
        release.save(state / "status.json", {"at": release.now(), "message": message})


def attempted(state, baseline):
    """Include in-flight jobs and failed attempts even when no pair scored."""
    trials = state / "trials"
    jobs = (read(p) for p in (trials / "runs").glob("*/job.json"))
    seen = {job["candidate"] for job in jobs if job["baseline"] == baseline}
    log = trials / "events.jsonl"
    if log.is_file():
        with log.open() as stream:
            for line in stream:
                event = json.loads(line)
                if event.get("baseline") == baseline:
                    seen.add(event["candidate"])
    return seen


def unplayed(state, trial):
    local = promotion.evaluate(state / "trials", trial["candidate"], trial["baseline"])
    return not (local["pairs"] or local["runs"] or local["excluded"])


def advance(state, source, head):
    """Follow committed gameplay until the first fixture claim under the release lock."""
    path = state / "trial.json"
    trial = read(path) if path.is_file() else {}
    reference = read(state / "reference.json")
    fingerprint = release.gameplay(source)
    if trial.get("baseline") != reference["snapshot"]:
        trial = {}
    changed = fingerprint not in {
        reference["source"],
        trial.get("source"),
        reference.get("challenger_source"),
    }
    waiting = not trial.get("active") and not trial.get("qualified")
    if waiting and not changed:
        return "hold", "Waiting for a different gameplay change"
    queued = (
        trial.get("active")
        and not trial.get("qualified")
        and trial.get("sampling") == COVERAGE
    )
    if changed and (waiting or queued):
        seen = attempted(state, reference["snapshot"])
        if waiting or (trial["candidate"] not in seen and unplayed(state, trial)):
            snap = freeze(source)
            require(
                release.gameplay(snap) == fingerprint, "snapshot does not match release"
            )
            if snap.name not in seen:
                trial = {
                    "active": True,
                    "sampling": COVERAGE,
                    "candidate": snap.name,
                    "baseline": reference["snapshot"],
                    "source": fingerprint,
                    "head": head,
                }
                release.save(path, trial)
            elif waiting:
                return "hold", "Waiting for an untested gameplay change"
    report = record(state, trial, reference)
    local = report["local"]
    if not report["eligible"]:
        if trial["active"] and local["pairs"] < SAMPLE:
            return "hold", trial_progress(state, trial, local)
        return (
            "hold",
            f"{local['pairs']}/{SAMPLE} matched games. {report['reasons'][0]}",
        )
    require(re.fullmatch("[a-f0-9]{40}", trial["head"]), "invalid candidate revision")
    return trial["head"], "Challenger passed matched games and exposure checks"


def review_challenger(state, source, head, reference, policy):
    """Review a verified challenger after its own ladder exposure."""
    trial = read(state / "trial.json")
    report = decision(state, trial, reference)
    if not report["eligible"]:
        return "hold", report["reasons"][0]
    proof = read(source / policy.RECEIPT)
    require(
        proof["candidate"] == trial["candidate"]
        and proof["build"] == trial["head"][:12]
        and proof["sha256"] == policy.digests(source)
        and trial["source"] == reference["challenger_source"],
        "wrong challenger packages",
    )
    # Ladder results are a regression check. Only the frozen local pairs
    # establish the direction of the change against the reference.
    snapshot = ladder_exposure.replay_snapshot(state.parent.resolve().parent.parent)
    matches = ladder_exposure.performance.recent(snapshot)
    for name in sorted(TRIAL_NAMES):
        games = [
            g
            for g in matches["games"]
            if g["bot"] == name
            and utc_time(g["at"]) > utc_time(reference["uploads"][name])
        ]
        require(len(games) == report["exposure"]["counts"][name], "listing changed")
        if sum(g["delta"] for g in games) < 0:
            reference["review"] = False
            release.save(state / "reference.json", reference)
            return (
                "hold",
                f"{name} lost rating in external games. Keep the existing reference.",
            )
    native = source / "ladder" / "native"
    if native.is_symlink() or native.exists():
        reference.update(
            snapshot=trial["candidate"], source=trial["source"], review=False
        )
        release.save(state / "reference.json", reference)
        return (
            "hold",
            "Updated the local Racket benchmark after reviewing the v2 challenger.",
        )
    # This is a separate dispatch against exactly the same four archives.
    # Keep the ledger before sending, so an interrupted run cannot dispatch twice.
    pending = state / "pending.json"
    receipt = {
        "scope": "v1",
        "head": head,
        "source": trial["source"],
        "snapshot": trial["candidate"],
        "prior_md5": reference["md5"],
    }
    release.save(pending, receipt)
    receipt["push_run"] = release.watch(
        release.DEPLOY,
        head,
        "workflow_dispatch",
        bots="v1",
        request_matches="0",
        activate_competition="true",
    )
    release.save(pending, receipt)
    release.verify(state, head)
    return (
        "hold",
        "Promoted the measured challenger to v1. Cheese entries kept their builds.",
    )


def prepare(state, source, head):
    sys.path.insert(0, str(source / "tools"))
    import arena_policy as policy

    if policy.prior_packages(head) == policy.BROKEN:
        if not (state / "trial.json").is_file():
            return "hold", "Waiting for the verified repair snapshot"
        # Keep the emergency release on the original repair while main evolves.
        trial = read(state / "trial.json")
        require(
            trial["head"] == "a548758c6715f8db62264c16b53a106171b117f6",
            "missing pinned repair source",
        )
        return "repair", "Verify the one-time gas recovery"
    if not (state / "reference.json").is_file():
        return "hold", "Waiting for a verified reference with all 12 upload checksums"
    reference = read(state / "reference.json")
    if reference.get("review"):
        return review_challenger(state, source, head, reference, policy)
    return advance(state, source, head)


def certify(state, source, head):
    # Import from the release workspace so the checks match those run on GitHub.
    sys.path.insert(0, str(source / "tools"))
    import arena_policy as policy

    trial = read(state / "trial.json")
    reference = read(state / "reference.json")
    report = decision(state, trial, reference)
    require(report["eligible"] and trial["qualified"], "trial no longer qualifies")
    for role in ("baseline", "candidate"):
        snap = ROOT / trial[role]
        require(index(snap) == read(snap / "identity.json"), "snapshot changed")
        require(
            release.gameplay(snap)
            == (reference if role == "baseline" else trial)["source"],
            "different gameplay in " + role,
        )
    require(release.gameplay(source) == trial["source"], "package source changed")
    require(policy.versions(source) == trial["head"][:12], "wrong build")
    proof = dict(
        **report,
        candidate=trial["candidate"],
        baseline=trial["baseline"],
        build=trial["head"][:12],
        before=policy.prior_packages(head),
        sha256=policy.digests(source),
    )
    release.save(source / policy.RECEIPT, proof)
    require(
        policy.select(source, proof["before"], {*policy.PACKAGES, policy.RECEIPT})
        == {"v2"},
        "unexpected upload scope",
    )


if __name__ == "__main__":
    action, folder, head = sys.argv[1:]
    state = Path(folder).resolve()
    if action == "prepare":
        result, message = prepare(state, Path.cwd(), head)
        release.save(state / "status.json", {"at": release.now(), "message": message})
        print(result)
    elif action == "certify":
        certify(state, Path.cwd(), head)
    else:
        sys.exit("unknown rollout action")
