"""Verify worker redirects under player vision and export route inputs.

Times are absolute loops. A selection is a worker on one redirect. Count
repeat selections separately, including when reporting active orders.
SC2 can offset individual Move targets during a group command. Report
exact matches separately and keep observed points for inspection.
"""

import argparse
import gzip
import hashlib
import json
import shutil
from collections import Counter
from pathlib import Path

import observe_workers as obs


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


def save(path, data):
    path.write_text(json.dumps(data, allow_nan=False) + "\n")


def games(data):
    if "pairs" in data:
        for pair in data["pairs"]:
            for arm in ("baseline", "candidate"):
                yield dict(
                    pair[arm], fixture=pair["fixture"], arm=arm, snapshot=data[arm]
                )
    else:
        yield from data["games"]


def stage(source, dest, seeds, arm="candidate"):
    """Stage exact local replay bytes. Numeric file IDs follow argument order."""
    raw = source.read_bytes()
    report = json.loads(raw)
    if len(set(seeds)) != len(seeds):
        raise ValueError("repeat seed")
    tasks = []
    for mid, seed in enumerate(seeds, 1):
        matches = [
            g for g in games(report) if g["arm"] == arm and g["fixture"][3] == seed
        ]
        if len(matches) != 1:
            raise ValueError(f"expected one matched fixture for seed {seed}")
        row = matches[0]
        replay = Path(row["replay"]).read_bytes()
        if (
            digest(replay) != row["sha"]
            or row["side"] != 1
            or row["base_build"] != obs.BUILD
        ):
            raise ValueError(f"invalid trial replay for seed {seed}")
        samples = obs.redirect_samples(row, report["follow_up_loops"])
        if not samples:
            raise ValueError(f"no redirects for seed {seed} on {arm}")
        job = {
            k: row[k] for k in ("entry", "sha", "side", "fixture", "arm", "snapshot")
        }
        job.update(
            mid=mid,
            sample_ticks=samples,
            wire_ticks=obs.order_ticks(row),
            redirects_sha256=digest(raw),
        )
        tasks.append((job, replay))
    dest.mkdir()
    for job, replay in tasks:
        (dest / f"{job['mid']}.SC2Replay").write_bytes(replay)
    shutil.copyfile(obs.__file__, dest / "observe_workers.py")
    save(dest / "contacts.json", {"games": [job for job, _ in tasks]})


def index_frames(frames):
    """Only the lower 32 bits of an SC2 observation tag appear in the replay."""
    known = {}
    index = {}
    for frame in frames:
        tick = frame["tick"]
        if tick in index:
            raise ValueError("duplicate frame")
        active = {tag: pt for tag, _health, pt in frame["active"]}
        if len(active) != len(frame["active"]):
            raise ValueError("duplicate active worker")
        workers = {}
        for raw, x, y, ability, *_ in frame["workers"]:
            key = raw & 0xFFFFFFFF
            if known.setdefault(key, raw) != raw or key in workers:
                raise ValueError("ambiguous worker tag")
            if raw not in active:
                raise ValueError("missing active order record")
            workers[key] = ([raw, x, y], ability, active.pop(raw))
        if active:
            raise ValueError("unmatched active worker")
        index[tick] = workers
    return index


def moves_to(unit, point):
    return bool(unit and unit[1] == 16 and unit[2] is not None and unit[2] == point)


def inspect(row, frames, horizon):
    samples = index_frames(frames)
    events, routes = [], []
    counts = Counter()
    distinct = set()
    lost = set()
    for move in row["moves"]:
        tick = move["tick"]
        complete = tick + horizon <= row["end"]
        if complete != move["complete"]:
            raise ValueError("inconsistent follow-up window")
        deaths = {
            d["tag"]: d["tick"]
            for d in move["deaths"]
            if tick < d["tick"] <= tick + horizon
        }
        seen = set()
        for change in move["redirects"]:
            start = change["from_tick"]
            tags = set(change["tags"])
            if (
                not tags
                or not tags.issubset(move["tags"])
                or tags & seen
                or len(tags) != len(change["tags"])
            ):
                raise ValueError("inconsistent redirect tags")
            seen.update(tags)
            if not 0 < start < tick <= row["end"]:
                raise ValueError("missing pre-order loop")
            for t, point in ((start, change["from_target"]), (tick, move["target"])):
                before = samples[t - 1]
                selected = [u[0] for k, u in before.items() if k in tags]
                if len(selected) != len(tags):
                    raise ValueError(f"missing selected worker before loop {t}")
                routes.append({"tick": t, "target": point, "workers": selected})
            members = []
            for tag in sorted(tags):
                previous = samples.get(start + 1, {}).get(tag)
                before = samples[tick - 1][tag]
                after = samples.get(tick + 1, {}).get(tag)
                exact = moves_to(after, move["target"])
                same = bool(
                    previous and previous[1] == 16 and moves_to(before, previous[2])
                )
                status = {
                    "previous_exact": moves_to(before, change["from_target"]),
                    "previous_unchanged": same,
                    "original_missing": previous is None,
                    "after_exact": exact,
                    "after_offset": bool(
                        after and after[1] == 16 and after[2] is not None and not exact
                    ),
                    "after_missing": after is None,
                }
                counts.update(status)
                counts["selections"] += 1
                if complete:
                    distinct.add(tag)
                    if tag in deaths:
                        lost.add(tag)
                else:
                    counts["incomplete_selections"] += 1
                members.append(
                    {
                        "tag": tag,
                        "raw_tag": before[0][0],
                        "before": before[1:],
                        "after": after[1:] if after else None,
                        "original": previous[1:] if previous else None,
                        **status,
                        "death_loop": deaths.get(tag),
                    }
                )
            events.append(
                {
                    "tick": tick,
                    "from_tick": start,
                    "target": move["target"],
                    "from_target": change["from_target"],
                    "complete": complete,
                    "members": members,
                }
            )
    counts.update({"workers": len(distinct), "lost": len(lost)})
    return {"counts": dict(counts), "events": events}, sorted(
        routes, key=lambda r: r["tick"]
    )


def report(source, captures, dest):
    raw = source.read_bytes()
    data = json.loads(raw)
    by_sha = {}
    for row in games(data):
        if row["sha"] in by_sha:
            raise ValueError("duplicate replay")
        by_sha[row["sha"]] = row
    totals = Counter()
    evidence = []
    inputs = {}
    for path in sorted(captures.glob("*.json.gz")):
        with gzip.open(path) as stream:
            capture = json.load(stream)
        game = capture["game"]
        mid = game["mid"]
        row = by_sha.pop(game["sha"], None)
        if (
            not row
            or game["side"] != row["side"]
            or mid != row.get("mid", mid)
            or type(mid) is not int
            or mid in inputs
            or path.name != f"{mid}.json.gz"
            or capture["build"] != obs.BUILD
            or row["base_build"] != obs.BUILD
            or game.get("redirects_sha256", digest(raw)) != digest(raw)
        ):
            raise ValueError(f"capture does not match report for {path}")
        folder = captures.resolve() / str(mid)
        required = {0} | {
            tick - dt
            for m in row["moves"]
            for r in m["redirects"]
            for tick in (m["tick"], r["from_tick"])
            for dt in (1, 5)
            if tick >= dt
        }
        if (
            not required.issubset(game["wire_ticks"])
            or not (folder / "info.pb").is_file()
            or any(not (folder / f"{t}.pb").is_file() for t in game["wire_ticks"])
        ):
            raise ValueError(f"missing wire observations for {mid}")
        result, rows = inspect(row, capture["frames"], data["follow_up_loops"])
        for field in ("workers", "lost", "selections"):
            expected = result["counts"].get(field, 0)
            if field == "selections":
                expected -= result["counts"].get("incomplete_selections", 0)
            if expected != row["redirects"][field]:
                raise ValueError(f"inconsistent replay counts for {mid}")
        totals.update(result["counts"])
        result.update(
            {
                k: row[k]
                for k in (
                    "sha",
                    "side",
                    "entry",
                    "arm",
                    "fixture",
                    "snapshot",
                    "result",
                )
                if k in row
            }
        )
        result.update(
            mid=mid,
            map_sha256=capture["map_sha256"],
            report_hash_verified="redirects_sha256" in game,
            full_wire_history=set(obs.order_ticks(row)).issubset(game["wire_ticks"]),
        )
        evidence.append(result)
        inputs[mid] = {"folder": str(folder), "side": row["side"], "rows": rows}
    if not evidence:
        raise ValueError("no captures")
    dest.mkdir()
    for mid, packet in inputs.items():
        save(dest / f"{mid}.json", packet)
    save(
        dest / "summary.json",
        {
            "redirects_sha256": digest(raw),
            "follow_up_loops": data["follow_up_loops"],
            "counts": dict(totals),
            "games": evidence,
        },
    )
    return dict(totals)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    stage_parser = sub.add_parser(
        "stage", help="stage local trial replays for observe_workers.py --wire"
    )
    stage_parser.add_argument("trial", type=Path)
    stage_parser.add_argument("dest", type=Path)
    stage_parser.add_argument("seeds", nargs="+", type=int)
    stage_parser.add_argument(
        "--arm", choices=("baseline", "candidate"), default="candidate"
    )
    check = sub.add_parser(
        "report", help="read ladder or trial redirects and raw captures"
    )
    check.add_argument("source", type=Path)
    check.add_argument("captures", type=Path)
    check.add_argument("dest", type=Path)
    args = parser.parse_args()
    try:
        if args.command == "stage":
            stage(args.trial, args.dest, args.seeds, args.arm)
        else:
            print(json.dumps(report(args.source, args.captures, args.dest)))
    except (OSError, ValueError, KeyError, TypeError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
