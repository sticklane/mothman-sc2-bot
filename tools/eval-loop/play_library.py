"""Publish the offline replay browser, collect drill priorities and rescan new recordings."""

import argparse
import fcntl
import hashlib
import json
import logging
import os
import time
import zipfile
from collections import Counter, defaultdict
from pathlib import Path

import friendly_fire
from coach import run
from play_review import TRACKER_VERSION, encode, parse, references, save
from replay_archive import OUTPUT, connect, scan
from roach_review import publish_roaches

DRILLS = {
    ("PvT", "Marine"): ["sc2-def-rd23-pvt-marine-mineral-defense"],
    ("TvP", "Stalker"): ["sc2-def-rd24-tvp-stalker-mineral-defense"],
    ("ZvT", "Marine"): ["sc2-def-rd26-zvt-marine-mineral-defense"],
    ("PvZ", "Zergling"): [
        "sc2-real-p06-early-12pool-zealot-adept-vs-lings",
        "sc2-pvz-m02-speedling-flood-incomplete-wall-hold",
        "sc2-real-p12-12pool-probe-zealot-mineral-hold",
        "sc2-econ-e04-6ling-runby-mineral-defense",
    ],
    ("TvZ", "Zergling"): [
        "sc2-real-t06-early-12pool-marines-reaper-vs-lings",
        "sc2-def-rd13-tvz-speedling-runby-defense",
    ],
    ("TvP", "Adept"): ["sc2-econ-e03-3adept-scv-mineral-defense"],
    ("ZvT", "Hellion"): ["sc2-def-rd03-zvt-hellion-runby-defense"],
    ("TvT", "Banshee"): [
        "sc2-def-rd32-tvt-banshee-mineral-cover",
        "sc2-def-rd33-tvt-banshee-distant-cover",
    ],
    ("ZvT", "Banshee"): ["sc2-def-rd09-zvt-cloaked-banshee-defense"],
    ("PvT", "Banshee"): ["sc2-def-rd10-pvt-cloaked-banshee-defense"],
    ("TvZ", "Mutalisk"): ["sc2-def-rd11-tvz-mutalisk-harass-defense"],
    ("PvZ", "Mutalisk"): ["sc2-def-rd12-pvz-mutalisk-harass-defense"],
    ("TvP", "DarkTemplar"): ["sc2-def-rd15-tvp-dt-runby-defense"],
    ("ZvP", "DarkTemplar"): ["sc2-def-rd16-zvp-dt-runby-defense"],
    ("ZvP", "Zealot"): ["sc2-def-rd17-zvp-chargelot-runby-defense"],
    ("TvP", "Zealot"): ["sc2-def-rd18-tvp-chargelot-runby-defense"],
    ("ZvZ", "Zergling"): [
        "sc2-real-z12-12pool-queen-ling-drone-mineral-hold",
        "sc2-def-rd25-zvz-speedling-mineral-defense",
    ],
    ("ZvT", "Reaper"): ["sc2-econ-e02-reaper-harass-mineral-defense"],
    ("PvT", "Reaper"): ["sc2-def-rd14-pvt-reaper-harass-defense"],
    ("PvP", "Oracle"): ["sc2-def-rd29-pvp-oracle-probe-recovery"],
    ("TvP", "Oracle"): ["sc2-def-rd07-tvp-oracle-harass-defense"],
    ("ZvP", "Oracle"): ["sc2-def-rd08-zvp-oracle-harass-defense"],
}


OFFENSE = {
    ("TvP", "Marine"): ["sc2-runby-ro26-tvp-marine-probe-raid"],
    ("TvZ", "Marauder"): ["sc2-runby-ro27-tvz-marauder-drone-raid"],
    ("PvZ", "Zealot"): ["sc2-runby-ro21-pvz-chargelot-runby-drones"],
    ("PvT", "Zealot"): ["sc2-runby-ro22-pvt-chargelot-runby-scvs"],
    ("ZvT", "Mutalisk"): ["sc2-runby-ro13-zvt-mutalisk-harass-scvs"],
    ("ZvP", "Mutalisk"): ["sc2-runby-ro14-zvp-mutalisk-harass-probes"],
    ("TvP", "Reaper"): ["sc2-runby-ro18-tvp-reaper-harass-probes"],
    ("TvZ", "Banshee"): ["sc2-runby-ro11-tvz-cloaked-banshee-harass-drones"],
    ("TvP", "Banshee"): ["sc2-runby-ro12-tvp-cloaked-banshee-harass-probes"],
    ("TvZ", "Hellion"): ["sc2-runby-ro03-tvz-hellion-runby-drones"],
    ("TvP", "Hellion"): ["sc2-runby-ro05-tvp-blueflame-hellion-runby-probes"],
    ("PvZ", "Adept"): ["sc2-runby-ro07-pvz-glaive-adept-runby-drones"],
    ("PvT", "Adept"): ["sc2-runby-ro06-pvt-3adept-shade-runby-scvs"],
    ("PvZ", "Oracle"): ["sc2-runby-ro10-pvz-oracle-pulsar-beam-drones"],
    ("PvT", "Oracle"): ["sc2-runby-ro09-pvt-oracle-pulsar-beam-scvs"],
    ("ZvT", "Zergling"): ["sc2-runby-ro16-zvt-speedling-runby-scvs"],
    ("ZvP", "Zergling"): ["sc2-runby-ro15-zvp-speedling-runby-probes"],
    ("TvZ", "Reaper"): ["sc2-runby-ro17-tvz-reaper-harass-drones"],
}


def drill_history(out):
    results = {}
    for path in sorted((out.parent / "runs").glob("*/comparison.json")):
        if not path.parent.name.endswith(("-drill", "-target")):
            continue
        job = json.loads((path.parent / "job.json").read_text())
        for row in json.loads(path.read_text()):
            if row.get("delta") is not None:
                results[row["id"]] = [
                    job["revision"][:8],
                    row["baseline_result"],
                    row["result"],
                ]
    return results


def import_packs(folder):
    """Only explicit pro inbox ZIPs. Never use a member filename as an output path."""
    folder.mkdir(exist_ok=True, parents=True)
    for source in folder.glob("*.zip"):
        if source.stem in {"", ".", ".."}:
            continue
        target = folder / source.stem
        if target.is_symlink():
            continue
        stamp = target / "import.json"
        if (
            stamp.exists()
            and json.loads(stamp.read_text()).get("mtime") == source.stat().st_mtime_ns
        ):
            continue
        target.mkdir(exist_ok=True)
        errors = []
        with zipfile.ZipFile(source) as pack:
            if sum(x.file_size for x in pack.infolist()) > 4 * 1024**3:
                raise ValueError("Pack exceeds 4 GiB unpacked")
            for item in pack.infolist():
                if not item.filename.lower().endswith(".sc2replay"):
                    continue
                try:
                    if item.file_size > 32 * 1024**2:
                        raise ValueError("Replay too large")
                    raw = pack.read(item)
                    path = target / (hashlib.sha256(raw).hexdigest() + ".SC2Replay")
                    if not path.exists():
                        tmp = path.with_suffix(".part")
                        tmp.write_bytes(raw)
                        game = parse(tmp)
                        if (
                            game["speed"] != 4
                            or len(game["bases"]) != 2
                            or game["build"] < 38215
                        ):
                            raise ValueError("Not a standard Faster LotV replay")
                        tmp.replace(path)
                except Exception as exc:  # noqa: BLE001
                    errors.append([item.filename, str(exc)])
        save(stamp, encode({"mtime": source.stat().st_mtime_ns, "errors": errors}))


def publish(out=OUTPUT):
    db = connect(out)
    library = []
    errors = []
    stats = Counter()
    pressure = defaultdict(Counter)
    examples = {}
    sources = {}
    stats["updated"] = int(time.time())
    paths = db.execute("select sha,path,mtime from files order by mtime")
    for k, path, mtime in paths:
        stats["files"] += 1
        trial = "/runtime/release/trials/runs/" in path and "/arena/runs/ladder/replays/" in path
        current = "/eval-loop/runtime/runs/" in path
        if k not in sources or trial or (current and not sources[k][3]):
            sources[k] = (path, mtime, current, trial)
    refs = references(out)
    refkeys = {r["key"][3:] for r in refs}
    roach_games = [
        (r["key"][3:], r["side"], sources[r["key"][3:]][0], "Pro")
        for r in refs
        if r["match"] == "ZvP" and r["key"][3:] in sources
    ]
    for key, err, profiles, fault in db.execute(
        "select sha,games.error,profiles,review.error from games left join review using(sha)"
    ):
        path, mtime, current, trial = sources[key]
        stats["unique"] += 1
        if err or fault or not profiles:
            reason = err or fault or "Pending"
            if "NoneType" in reason:
                reason = "Missing tracker or unreadable replay metadata"
            errors.append([Path(path).name, reason])
            continue
        stats["reviewed"] += 1
        group = "Archive"
        tag = ""
        arm = ""
        snapshot = ""
        if current or trial:
            run_id, side, _ = path.split(
                "/runtime/release/trials/runs/" if trial else "/runtime/runs/"
            )[1].split("/", 2)
            root = out.parent / "release/trials" if trial else out.parent
            meta = root / "runs" / run_id / "job.json"
            tag = run_id.split("-", 1)[1] + " · " + side
            if meta.exists():
                job = json.loads(meta.read_text())
                revision = job["revision"][:8]
                snapshot = job.get(side, "") if side in ("candidate", "baseline") else ""
                if trial:
                    revision = snapshot.removeprefix("candidate-")[:8]
                tag += " · " + revision
                arm = f"{side} {revision}"
        for r in json.loads(profiles):
            bot = "mothman" in r["name"].lower()
            practice = (
                "MicroDummy" in [r["name"], r["opp"]] or "/replays/arena_" in path
            )
            group = (
                "Trial"
                if trial
                else "Pro"
                if key in refkeys
                else "Drill"
                if practice
                else "Loop"
                if current
                else "Mothman"
                if bot
                else "Archive"
            )
            library.append(
                [
                    key,
                    r["side"],
                    r["name"],
                    r["opp"],
                    r["match"],
                    r["map"],
                    r["result"],
                    r["n"],
                    r["flags"],
                    group,
                    tag,
                    mtime // 1000000000,
                    r["opening"],
                    r.get("patch"),
                    # The second player can be a packaged sparring opponent.
                    snapshot if r["side"] == 1 else "",
                ]
            )
            if (
                not bot
                or trial
                or practice
                or not r["standard"]
                or key in refkeys
                or "-confirm/" in path
                or "confirm ·" in tag
            ):
                continue
            if r["match"] == "ZvP" and not r["opp"].startswith("Mothman"):
                if arm and r["name"] == "Mothman-Z":
                    roach_games.append((key, r["side"], path, arm))
                elif (
                    not current
                    and r["name"] == "Mothman-Z2"
                    and r["result"] in ("Win", "Loss")
                ):
                    label = "Z2 wins" if r["result"] == "Win" else "Z2 losses"
                    roach_games.append((key, r["side"], path, label))
            stats["bot"] += 1
            stats["episodes"] += r["n"]
            stats["paired"] += r["paired"]
            stats["graded"] += r["graded"]
            used = set()
            for tick, area, threat, w, gap, metric in r["cases"]:
                if metric == "Nonworker kill balance" and gap < 3:
                    continue
                group_key = (r["match"], area, threat)
                if group_key in used:
                    continue
                used.add(group_key)
                counter = pressure[group_key]
                counter["games"] += 1
                counter["wins"] += int(r["result"] == "Win")
                if (
                    group_key not in examples
                    or (r["result"] == "Win", mtime) > examples[group_key][:2]
                ):
                    examples[group_key] = (
                        r["result"] == "Win",
                        mtime,
                        key,
                        r["side"],
                        tick,
                    )
    db.close()
    library.sort(key=lambda x: (x[9] != "Loop", -x[11]))
    queue = []
    for (match, area, threat), counts in sorted(
        pressure.items(), key=lambda v: -v[1]["games"]
    ):
        ex = examples[match, area, threat][2:]
        drills = (
            OFFENSE
            if area.startswith("Away")
            else DRILLS
            if area.startswith("Home")
            else {}
        ).get((match, threat), [])
        queue.append(
            [match, area, threat, counts["games"], counts["wins"], *ex, drills]
        )
    results = drill_history(out)
    save(out / "coverage.json", encode({"stats": stats, "errors": errors}))
    save(
        out / "library.js",
        "const LIB="
        + encode(library)
        + ", PRO="
        + encode(refs)
        + ", QUEUE="
        + encode(queue)
        + ", STATS="
        + encode(stats)
        + ", RETEST="
        + encode(results)
        + ";",
    )
    try:
        friendly_fire.refresh(out)
        friendly_fire.publish(out)
    except Exception:
        logging.getLogger(__name__).exception("Friendly fire report failed")
    publish_browser(out, errors)
    publish_roaches(out, roach_games)
    print(stats, flush=True)


def publish_browser(out, errors):
    template = Path(__file__).with_name("play_review.html").read_text()
    save(out / "index.html", template.replace("/*ERRORS*/[]", encode(errors)))


def refresh_dashboard():
    from health import render
    from loop import read
    from scheduler import LANES, STATE, STATUS

    try:
        if STATUS.exists():
            render(read(STATUS), LANES, STATE, "dashboard.html")
    except Exception:
        logging.getLogger(__name__).exception("Dashboard refresh failed")


def review_completed(out=OUTPUT):
    """Catch up between simulations when the dedicated reviewer is absent."""
    from decision_review import refresh_locked
    from performance import publish as publish_performance
    from run_clips import prepare

    decisions = out / "decisions"
    decisions.mkdir(exist_ok=True, parents=True)
    with (out / "watch.lock").open("a") as watch, (decisions / "sync.lock").open("a") as sync:
        try:
            for lock in (watch, sync):
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("Replay review already active", flush=True)
            return
        runs = out.parent / "runs"
        lanes = {"target", "screen", "confirm", "drill", "external", "attack", "defense"}
        completed = sorted(
            path for path in runs.glob("*/comparison.json")
            if path.parent.name.rsplit("-", 1)[-1] in lanes
        )
        trials = sorted((out.parent / "release/trials/runs").glob("*/comparison.json"))
        inbox = out.parent.parent / "inputs" / "pro-packs"
        sources = completed + trials + sorted(inbox.glob("*.zip")) + sorted(inbox.glob("*/*.SC2Replay"))
        # Arena writes finished replays atomically beside the evaluator.
        # Include earlier download folders, but ignore polling receipts.
        arena = []
        for folder in sorted(out.parents[2].glob("replay-review-*")):
            matches = sorted(folder.glob("[0-9]*.SC2Replay"))
            if matches:
                arena.append(folder)
                sources.extend(matches)
        checkpoint = out / "completed-inputs.json"
        stamp = encode([TRACKER_VERSION, [[str(f), f.stat().st_mtime_ns] for f in sources]])
        if not sources or (
            checkpoint.exists() and checkpoint.read_text() == stamp
            and not (decisions / "pending").exists()
            and (decisions / "practice.json").exists()
        ):
            return
        imported = False
        try:
            import_packs(inbox)
            imported = True
        except Exception:
            logging.getLogger(__name__).exception("Replay pack import failed")
        # Include older batches so an interrupted worker cannot leave a hole.
        # Opponent packages can ship their own replay libraries.
        trial_replays = [
            p.parent / arm / "arena/runs/ladder/replays"
            for p in trials for arm in ("baseline", "candidate")
        ]
        scan(out, roots=[inbox, *(p.parent for p in completed), *trial_replays, *arena], workers=2)
        run(out, workers=2)
        refresh_locked(out, decisions)
        publish(out)
        if imported:
            save(checkpoint, stamp)
        for task in (publish_performance, prepare):
            try:
                task(out.parent)
            except Exception:
                logging.getLogger(__name__).exception("Failed to refresh %s", task.__module__)
        refresh_dashboard()


def main():
    from decision_review import sync
    from performance import publish as publish_performance
    from run_clips import prepare

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--completed", action="store_true", help="Review finished arena batches once")
    args = parser.parse_args()
    os.nice(10)
    if args.completed:
        review_completed()
        return
    OUTPUT.mkdir(exist_ok=True, parents=True)
    with (OUTPUT / "watch.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        refresh_dashboard()
        while True:
            try:
                import_packs(OUTPUT.parent.parent / "inputs/pro-packs")
            except Exception:
                logging.getLogger(__name__).exception("Replay pack import failed")
            try:
                scan()
                run(OUTPUT)
                publish()
            except Exception:
                logging.getLogger(__name__).exception("Archive sweep failed")
            try:
                sync()
            except Exception:
                logging.getLogger(__name__).exception("Decision review failed")
            try:
                publish_performance(OUTPUT.parent)
            except Exception:
                logging.getLogger(__name__).exception("Performance report failed")
            try:
                prepare(OUTPUT.parent)
            except Exception:
                logging.getLogger(__name__).exception("Highlight generation failed")
            for _ in range(24):
                refresh_dashboard()
                time.sleep(5)


if __name__ == "__main__":
    main()
