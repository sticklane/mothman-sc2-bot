"""Single-writer local evaluator. Keep state across restarts, separate CPU and SC2 admission."""

import argparse
import fcntl
import json
import shutil
import signal
import subprocess
import sys
import time
import traceback
from datetime import UTC, datetime
from pathlib import Path

import rust_lane
import storage_guard
from freeze import ARENA, BASE, REPO, ROOT, daemon, freeze
from league_practice import credit_league
from loop import HOME, digest, read, require, sha
from pair import chunk, make_plan, save

STATE = HOME / "runtime"
STATUS = STATE / "status.json"
LANES = {
    "cpu": ["macro", "histogram"],
    "sc2": ["target", "screen", "drill", "external", "attack", "defense", "confirm"],
}
IMAGE = "docker.io/aiarena/arenaclient-combined:v0.8.0"
INPUTS = ("revision", "baseline", "candidate", "plan")


def utc():
    return datetime.now(UTC).isoformat(timespec="seconds")


def occupied(native, line):
    name, image, command = line.split("\t", 2)
    # Archive observations run continuously alongside the evaluation queue.
    if (
        name.startswith("mothman-archive-")
        and image == IMAGE
        and command.startswith(
            (
                "-B /input/archive_vision.py --shard ",
                "-B /study/archive_vision.py --shard ",
            )
        )
    ):
        return False
    return name.lower().startswith(native.SC2_CONTAINER_NAME_PREFIXES) or any(
        term in image.lower() for term in native.SC2_IMAGE_SUBSTRINGS
    )


def admission():
    native = daemon(BASE)
    rt = native.detect_container_runtime()
    if not rt:
        return "container runtime unavailable"
    listing = ["ps", "--no-trunc", "--format", "{{.Names}}\t{{.Image}}\t{{.Command}}"]
    for args in (["image", "inspect", IMAGE], listing):
        try:
            proc = subprocess.run(
                [rt, *args],
                check=False,
                capture_output=True,
                text=True,
                timeout=12,
            )
            if proc.returncode:
                return proc.stderr.strip()[-350:] or "runtime probe failed"
        except (OSError, subprocess.TimeoutExpired) as exc:
            return str(exc)
    for line in proc.stdout.splitlines():
        if line.count("\t") < 2:
            return "incomplete container listing"
        if occupied(native, line):
            return "another SC2 container is active"
    return ""


def practice_goal(state):
    if "practice_goal_seconds" in state:
        return state["practice_goal_seconds"]
    # An older scheduler may have drained its last match before upgrading.
    matches = [job for lane, job in state["jobs"].items()
               if lane in LANES["sc2"] and lane not in ("target", "drill")
               and job.get("exit_code") == 0 and "finished" in job and "started" in job]
    if not matches:
        return 0
    latest = max(matches, key=lambda job: job["finished"])
    return 2 * max(0, latest["finished"] - latest["started"])


def drill_floor(state):
    """Use actual SC2 worker time, including any trials in the last match batch."""
    matches = [
        job for lane, job in state["jobs"].items()
        if lane in LANES["sc2"] and lane not in ("target", "drill")
        and "finished" in job and "started" in job
    ]
    last = max(matches, key=lambda job: job["finished"], default=None)
    elapsed = last["finished"] - last["started"] if last else 0
    return max(24 * 3600, 19 * elapsed)


def choose(pool, state, now):
    if state.get("rust_practice"):
        return rust_lane.choose(pool, state, now)
    jobs = state["jobs"]
    revision = state["revision"]

    def due(k):
        j = jobs.get(k, {})
        if k == "confirm":
            queue = state.get("confirmations")
            return bool(queue) and (
                j.get("target") != queue[0]["revision"] or j.get("retry", 0) <= now
            )
        if j.get("retry", 0) > now and j.get("target") == revision:
            return False
        # Fixed CPU suites replay identical inputs. Only a completed
        # comparison records the revision, so failed attempts still retry.
        if pool == "cpu" or k in ("screen", "target"):
            return j.get("revision") != revision
        return True

    ready = sorted(
        (k for k in LANES[pool] if due(k)),
        key=lambda k: jobs.get(k, {}).get("started", 0),
    )
    if pool == "sc2" and state.get("drills_first"):
        # Backoff, a new snapshot, queued confirmations and catalog rollover
        # cannot bypass the shared time budget. Never bank extra match slots.
        if state.get("practice_seconds", 0) < drill_floor(state):
            return next((k for k in ("target", "drill") if k in ready), None)
        if "target" in ready:
            return "target"
    if pool == "sc2" and ready and ready[0] != "confirm":
        practice = [k for k in ("target", "drill") if k in ready]
        matches = [k for k in ready if k not in practice]
        # Keep an overdue confirmation in its original slot. Otherwise
        # practice on new code first, then advance through fresh shards.
        # A screen can take an hour while a shard takes two minutes.
        # Stop at one catalog pass even if the time target is still unmet.
        batches = state.get("practice_batches", 0)
        more = batches < 3 or state.get("practice_seconds", 0) < practice_goal(state)
        if practice and (not matches or (more and batches < state.get("shard_count", 3))):
            return practice[0]
        ready = matches
    return ready[0] if ready else None


def event(kind, **data):
    with (STATE / "events.jsonl").open("a") as log:
        print(json.dumps(dict(time=utc(), event=kind, **data)), file=log)


def refresh(state, base):
    config = STATE / "rust-practice.json"
    if base is None:
        settings = read(config)
        project = Path(settings["project"]).resolve(strict=True)
        folder = Path(settings.get("refresh", project / "ladder/refresh"))
        state["rust_practice"] = dict(rust_lane.plan(folder, project), project=str(project))
        state["intake_error"] = None
        return
    state.pop("rust_practice", None)
    candidate = freeze(REPO)
    revision = digest(
        [
            base.name,
            candidate.name,
            read(HOME / "policy.json"),
            read(HOME / "incidents.json"),
            read(ARENA / "bots/roster.json"),
            sorted(
                (p.name, p.stat().st_mtime_ns)
                for p in (ARENA / "maps").glob("*.SC2Map")
            ),
        ]
    )[:20]
    block = state["jobs"].get("screen", {}).get("count", 0)
    plan = STATE / "plans" / f"{revision}-{block}"
    if not (plan / "ready").exists():
        make_plan(base, candidate, plan, block)
        (plan / "ready").touch()
        event("planned", revision=revision, candidate=candidate.name, block=block)
    state.update(
        revision=revision,
        baseline=base.name,
        candidate=candidate.name,
        plan=str(plan),
        shard_count=len(read(plan / "shards.json")["shards"]),
        practice_goal_seconds=practice_goal(state),
        intake_error=None,
    )


def complete_pairs(result):
    return result["valid"] == result["expected"] > 0 and not result["faults"]


def panel_inputs(meta):
    """Pin the screen's holdout fixtures and both immutable source identities."""
    plan = Path(meta["plan"])
    require((plan / "ready").is_file(), "missing plan")
    # The active revision also includes mutable tactical incident lists.
    # Only check inputs used for the archived ladder fixtures here.
    details = read(plan / "details.json")
    rows = read(plan / "confirm.json")["matches"]
    require(
        rows and len({digest(r) for r in rows}) == len(rows),
        "invalid confirmation panel",
    )
    require(digest(read(HOME / "policy.json")) == details["policy"], "policy changed")
    roster = {r["name"]: r for r in read(ARENA / "bots/roster.json")}
    require(digest(roster) == details["roster"], "roster changed")
    for name in {r["map"] for r in rows}:
        require(
            sha(ARENA / "maps" / f"{name}.SC2Map") == details["maps"][name],
            "map changed",
        )
    pins = [
        sha(ROOT / meta[arm] / "identity.json") for arm in ("baseline", "candidate")
    ]
    return digest([pins, rows, details]), rows


def queue_confirmation(state, meta):
    # New screens can finish between batches of an older panel. Each
    # passing revision keeps its own plan and cursor through restarts.
    queue = state.setdefault("confirmations", [])
    revision = meta["revision"]
    if state["jobs"].get("confirm", {}).get("confirmed") == revision or any(
        p["revision"] == revision for p in queue
    ):
        return
    try:
        stamp, rows = panel_inputs(meta)
    except (KeyError, OSError, TypeError, ValueError) as exc:
        event("confirmation_unavailable", reason=str(exc), **meta)
        return
    panel = {k: meta[k] for k in INPUTS}
    panel.update(stamp=stamp, count=0, played=0, total=len(rows))
    queue.append(panel)
    state["confirm"] = queue[0]["revision"]


def retire_panel(state):
    queue = state["confirmations"]
    queue.pop(0)
    state["confirm"] = (
        queue[0]["revision"] if queue else state["jobs"]["confirm"].get("confirmed")
    )


def migrate_confirmation(state):
    """Recover an unstarted screen from the old single revision marker once."""
    if "confirmations" in state:
        return
    state["confirmations"] = []
    revision = state.get("confirm")
    if not revision or state["jobs"].get("confirm", {}).get("confirmed") == revision:
        return
    try:
        runs = STATE / "runs"
        for path in runs.glob("*-confirm/job.json"):
            if read(path)["revision"] == revision:
                raise ValueError("legacy panel already started")
        for path in sorted(runs.glob("*-screen/job.json"), reverse=True):
            meta = read(path)
            if meta["revision"] != revision:
                continue
            result = read(path.parent / "comparison.json")
            require(
                meta["lane"] == "screen" and complete_pairs(result) and result["delta"] > 0,
                "screen did not qualify",
            )
            queue_confirmation(state, meta)
            return
        raise ValueError("missing screen")
    except (KeyError, OSError, TypeError, ValueError) as exc:
        event("confirmation_unavailable", reason=str(exc), revision=revision)


def launch(pool, lane, state, lock):
    job = state["jobs"].setdefault(lane, {})
    if lane == "rust":
        path = STATE / "runs" / f"{time.time_ns()}-{lane}"
        path.mkdir(parents=True)
        details, command = rust_lane.prepare(state, job, path)
        meta = dict(lane=lane, path=str(path), start=time.time(), **details)
        return start_worker(pool, state, lock, meta, command)
    source = state
    if lane == "confirm":
        source = state["confirmations"][0]
        try:
            stamp, _ = panel_inputs(source)
            require(stamp == source["stamp"], "confirmation plan or snapshot changed")
        except (KeyError, OSError, TypeError, ValueError) as exc:
            event("confirmation_unavailable", reason=str(exc), **source)
            retire_panel(state)
            return None
    n = source["count"] if lane == "confirm" else job.get("count", 0)
    if job.get("target") != source["revision"]:
        job.update(failures=0, retry=0)
    path = STATE / "runs" / f"{time.time_ns()}-{lane}"
    path.mkdir(parents=True)
    meta = dict(
        lane=lane,
        number=n,
        path=str(path),
        start=time.time(),
        **{k: source[k] for k in INPUTS},
    )
    command = [
        sys.executable,
        "-Bu",
        str(HOME / "pair.py"),
        lane,
        ROOT / meta["baseline"],
        ROOT / meta["candidate"],
        path,
        str(n),
        meta["plan"],
    ]
    return start_worker(pool, state, lock, meta, command)


def start_worker(pool, state, lock, meta, command):
    path = Path(meta["path"])
    job = state["jobs"][meta["lane"]]
    save(path / "job.json", meta)
    with (path / "worker.log").open("w") as log:
        proc = subprocess.Popen(
            command,
            cwd=HOME,
            stdout=log,
            stderr=subprocess.STDOUT,
            start_new_session=True,
            pass_fds=(lock.fileno(),),
        )
    state["active"][pool] = meta
    job.update(started=meta["start"], target=meta["revision"])
    event("started", **meta)
    return proc


def finish_confirmation(state, meta, out):
    queue = state.get("confirmations", [])
    if not queue or any(queue[0][k] != meta[k] for k in INPUTS):
        # A pre-upgrade job has no frozen panel to advance.
        event("confirmation_unavailable", reason="untracked panel", **meta)
        return
    panel = queue[0]
    try:
        stamp, rows = panel_inputs(panel)
        require(stamp == panel["stamp"], "confirmation plan or snapshot changed")
        require(panel["count"] == meta["number"], "unexpected confirmation batch")
        batch = chunk(rows, meta["number"])
        result = read(out / "comparison.json")
        require(
            read(out / "fixtures.json")["matches"] == batch
            and result["expected"] == len(batch)
            and complete_pairs(result),
            "incomplete or invalid confirmation pairs",
        )
        # pair.py checks equal assets between arms. Also reject changes
        # between batches of the same panel, including opponent packages.
        pins = read(out / "baseline/summary.json")["ladder_worker"]["asset_pins"]
        require(
            panel.setdefault("roster", pins["roster_sha256"]) == pins["roster_sha256"],
            "roster changed",
        )
        for group in ("maps", "opponents"):
            seen = panel.setdefault(group, {})
            require(isinstance(pins[group], dict) and pins[group], f"missing {group}")
            for name, value in pins[group].items():
                require(seen.setdefault(name, value) == value, f"{group} changed")
    except (KeyError, OSError, TypeError, ValueError) as exc:
        # Retain censored or invalid comparisons without rerolling them.
        event("confirmation_incomplete", reason=str(exc), **meta)
    else:
        panel["count"] += 1
        panel["played"] += len(batch)
        if panel["played"] < len(rows):
            return
        state["jobs"]["confirm"]["confirmed"] = panel["revision"]
        event("confirmation_complete", **meta)
    retire_panel(state)


def finish(state, pool, code):
    meta = state["active"].pop(pool)
    lane = meta["lane"]
    job = state["jobs"][lane]
    out = STATE / meta["path"]
    done = code == 0 and (out / "comparison.json").exists()
    job.update(last=str(out), finished=time.time(), exit_code=code)
    if pool == "sc2" and lane not in ("target", "drill", "rust") and state.get("drills_first"):
        # A failed match attempt still consumed the occasional match slot.
        state.update(practice_batches=0, practice_seconds=0)
    if done:
        if pool == "sc2" and lane != "rust":
            elapsed = max(0, job["finished"] - meta.get("start", job["finished"]))
            if lane in ("target", "drill"):
                state["practice_batches"] = state.get("practice_batches", 0) + 1
                state["practice_seconds"] = state.get("practice_seconds", 0) + elapsed
            else:
                state.update(practice_batches=0, practice_seconds=0, practice_goal_seconds=2 * elapsed)
        job.update(
            count=meta["number"] + 1,
            revision=meta["revision"],
            failures=0,
            retry=0,
            latest=str(out),
        )
        if lane == "confirm":
            finish_confirmation(state, meta, out)
        if lane == "screen":
            cmp = read(out / "comparison.json")
            if complete_pairs(cmp) and cmp["delta"] > 0:
                queue_confirmation(state, meta)
    else:
        fails = job.get("failures", 0) + 1
        job.update(
            failures=fails, retry=time.time() + min(3600, 60 * 2 ** min(6, fails - 1))
        )
    event("completed" if done else "failed", exit_code=code, **meta)


def publish(state):
    save(STATUS, state)
    try:
        from health import render

        render(state, LANES, STATE)
    except Exception:  # noqa: BLE001 - log the fault and keep other lanes alive
        traceback.print_exc()


def run(lock, *, legacy=False):
    state = read(STATUS) if STATUS.exists() else {"jobs": {}, "active": {}}
    migrate_confirmation(state)
    for pool in list(state["active"]):
        path = STATE / state["active"][pool]["path"]
        finish(state, pool, 0 if (path / "comparison.json").is_file() else -1)
    live = {}
    state["rust_only"] = not legacy
    base = freeze(BASE, True) if legacy else None
    check = probe = 0
    draining = False

    def stop(*_):
        nonlocal draining
        draining = True

    for sig in [signal.SIGINT, signal.SIGTERM]:
        signal.signal(sig, stop)
    event("start")
    while True:
        now = time.time()
        for pool, proc in list(live.items()):
            if proc.poll() is None:
                continue
            finish(state, pool, proc.returncode)
            del live[pool]
            if pool == "sc2":
                probe = check = 0
        draining = draining or (STATE / "stop").exists()
        paused = (STATE / "pause").exists()
        state["drills_first"] = (STATE / "drills-first").exists()
        state["drill_floor_seconds"] = drill_floor(state) if legacy and state["drills_first"] else None
        state.update(
            heartbeat=utc(),
            status="draining" if draining else "paused" if paused else "running",
        )
        if draining and not live:
            break
        if not paused and not draining:
            state["disk_blocked"] = (
                shutil.disk_usage(STATE).free < storage_guard.PAUSE_GIB * storage_guard.GIB
            )
            if now >= check and not state["disk_blocked"]:
                try:
                    refresh(state, base)
                except Exception:  # noqa: BLE001 - log the fault and keep other lanes alive
                    state["intake_error"] = traceback.format_exc()[-1000:]
                    event("intake_error", error=state["intake_error"])
                check = now + 60
            if now >= probe and "sc2" not in live:
                if legacy and state["drills_first"]:
                    credit_league(STATE, state, LANES["sc2"], now)
                state["sc2_blocker"] = admission()
                probe = now + 120
                state["next_probe"] = probe
            if not state.get("intake_error") and not state["disk_blocked"]:
                for pool in LANES:
                    if pool in live or (pool == "sc2" and state.get("sc2_blocker")):
                        continue
                    lane = choose(pool, state, now)
                    if lane:
                        proc = launch(pool, lane, state, lock)
                        if proc is not None:
                            live[pool] = proc
        publish(state)
        time.sleep(5)
    state.update(status="stopped", heartbeat=utc())
    publish(state)
    event("stop")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["run", "run-legacy", "pause", "resume", "stop", "status", "drills-first", "balanced"])
    cmd = parser.parse_args().action
    if HOME != (Path.home() / "sc2-local-arena/eval-loop").resolve():
        sys.exit("Run the installed scheduler under ~/sc2-local-arena/eval-loop")
    STATE.mkdir(exist_ok=True)
    if cmd == "drills-first":
        (STATE / "drills-first").touch()
        return
    if cmd == "balanced":
        (STATE / "drills-first").unlink(missing_ok=True)
        return
    if cmd in ["pause", "stop"]:
        (STATE / cmd).touch()
        return
    if cmd == "resume":
        (STATE / "pause").unlink(missing_ok=True)
        return
    with (STATE / "lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            held = True
        else:
            held = False
        if cmd == "status":
            print(
                json.dumps(
                    dict(lock_held=held, **(read(STATUS) if STATUS.exists() else {})),
                    indent=2,
                )
            )
            return
        if held:
            sys.exit("scheduler or worker already active")
        (STATE / "stop").unlink(missing_ok=True)
        run(lock, legacy=cmd == "run-legacy")


if __name__ == "__main__":
    main()
