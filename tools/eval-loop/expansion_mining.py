"""Verify mineral returns to the original expansion from replay observations."""

import argparse
import gzip
import json
import shutil
from math import dist
from pathlib import Path

import observe_workers
from expansion_contact import RECOVERY_LIMIT, SITE, review


def deliveries(samples, hall, site=SITE):
    """Count cargo disappearing at this hall after a mineral return order."""
    previous = set()
    events = []
    for frame in samples:
        nearby = any(
            base[0] == hall and dist(base[1:3], site) < 1 for base in frame["halls"]
        )
        returning = set()
        for tag, x, y, ability, target, buffs in frame["workers"]:
            loaded = 271 in buffs or 272 in buffs
            if (
                nearby
                and loaded
                and target == hall
                and ability in (296, 299, 1184, 3667)
            ):
                returning.add(tag)
            if nearby and tag in previous and not loaded and dist((x, y), site) <= 3.5:
                events.append((frame["tick"], tag))
        previous = returning
    return events


def task(report, host):
    start = report["complete"]
    if start is None:
        return None
    return {
        "mid": int(host["replay_sha256"][:12], 16),
        "side": host["player_id"],
        "sha": host["replay_sha256"],
        "sample_ticks": list(
            range((start + 3) // 4 * 4, report.get("limit", RECOVERY_LIMIT), 4)
        ),
    }


def measure(report, host, capture):
    expected = task(report, host)
    events = []
    if expected:
        with gzip.open(capture, "rt") as f:
            data = json.load(f)
        frames = data["frames"]
        if (
            data["game"]["sha"] != expected["sha"]
            or data["game"]["side"] != expected["side"]
            or data["map_sha256"] != host["map_sha256"]
            or [r["tick"] for r in frames] != expected["sample_ticks"]
        ):
            raise ValueError("replay, player, map or capture interval mismatch")
        if frames and not any(
            u[0] == report["hall"] for f in frames for u in f["halls"]
        ):
            raise ValueError("original hall missing from worker observations")
        events = deliveries(frames, report["hall"], report.get("site", SITE))
    return {
        **report,
        "unloads": len(events),
        "first_unload": events[0][0] if events else None,
        "miners": len({tag for _, tag in events}),
    }


def raid_site(path):
    """Follow the original staffed expansion from just before the attack."""
    from expansion_raid import checked, groups

    host, _, frames = checked(path)
    miners, _ = groups(frames[:43], path.stem)
    units = frames[42]["units"]
    halls = [u for u in units if not u[1] and u[2] == 18]
    by_worker = {
        min(halls, key=lambda h: dist(h[3:5], w[3:5]))[0]
        for w in units
        if w[0] in miners
    }
    if len(by_worker) != 1:
        raise ValueError("original miners do not share one base")
    hall = next(h for h in halls if h[0] in by_worker)
    return {
        "hall": hall[0],
        "site": hall[3:5],
        "complete": 176,
        "limit": host["end_tick"],
        "collected": host["score"]["collected_minerals"],
    }, host


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["stage", "report"])
    parser.add_argument(
        "--raid", action="store_true", help="score expansion_raid trials"
    )
    parser.add_argument("folder", type=Path)
    parser.add_argument("matches", type=Path, nargs="+")
    args = parser.parse_args()
    source = args.folder / "in"
    output = args.folder / "out"
    jobs = {}
    if args.action == "stage":
        source.mkdir(parents=True, exist_ok=False)
        output.mkdir()
        shutil.copyfile(observe_workers.__file__, source / "observe_workers.py")
    for path in args.matches:
        if args.raid:
            report, host = raid_site(path)
        else:
            report = review(path, path.stem, recovery=True)
            host = json.loads(path.read_bytes())["host"]
        game = task(report, host)
        name = str(game["mid"]) if game else None
        if args.action == "report":
            capture = output / f"{name}.json.gz"
            print(json.dumps({"path": str(path), **measure(report, host, capture)}))
        elif game:
            if name in jobs:
                raise ValueError("repeated replay ID")
            jobs[name] = game
            shutil.copyfile(host["replay_path"], source / f"{name}.SC2Replay")
    if args.action == "stage":
        (source / "contacts.json").write_text(
            json.dumps({"games": list(jobs.values())})
        )
        (args.folder / "jobs.txt").write_text("".join(k + "\n" for k in jobs))


if __name__ == "__main__":
    main()
