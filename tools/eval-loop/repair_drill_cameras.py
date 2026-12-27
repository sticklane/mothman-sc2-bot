"""Audit drill framing and optionally publish corrected WebPs without editing replays."""

import argparse
import json
import os
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import drill_gallery as gallery
from clips import _streams
from drill_camera import opening, refocus


def check(row, cached):
    if row["fronts"] or row["category"] == "non-combat":
        return None
    previous = cached.get(row["key"])
    if previous and previous["sha"] == row["sha"] and previous["start"] == row["start"]:
        units = previous["events"]
    else:
        with _streams(Path(row["replay"])) as (archive, _, protocol):
            units = opening(
                protocol.decode_replay_tracker_events(
                    archive.read_file("replay.tracker.events")
                ),
                max(24, row["start"]),
            )
    target = refocus(row, units)
    if target:
        return dict(row, camera=target)
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=gallery.ROOT)
    parser.add_argument(
        "--scan", type=Path, help="Optional cached tracker events JSONL"
    )
    parser.add_argument("--jobs", type=int, default=2)
    parser.add_argument(
        "--render", action="store_true", help="Render and publish verified corrections"
    )
    args = parser.parse_args()
    catalog = json.loads((args.root / "index.json").read_bytes())["clips"]
    cache = {}
    if args.scan:
        with args.scan.open() as f:
            for line in f:
                row = json.loads(line)
                cache[row["key"]] = row
    clips = [result for row in catalog if (result := check(row, cache))]
    print(
        f"{len(clips)} displaced opening cameras in {len(catalog)} drills", flush=True
    )
    for row in clips:
        print(
            row["key"],
            row["center"],
            "->",
            row["camera"],
            row["end"] - max(row["start"], 24),
        )
    if not args.render or not clips:
        return
    os.environ.setdefault("PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION", "python")
    target = args.root / "refocused"
    (target / "media").mkdir(exist_ok=True, parents=True)
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        list(pool.map(lambda row: gallery.render_one(target, row), clips))
    failed = [
        row["key"]
        for row in clips
        if not gallery.full_rate(target / "media" / (row["key"] + ".json"), row)
    ]
    if failed:
        raise SystemExit(f"Failed camera repairs {failed}")


if __name__ == "__main__":
    main()
