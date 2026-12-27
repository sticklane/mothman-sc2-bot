"""Compare two Rust macro runs against a seeded difficulty-1 computer."""

import argparse
import json
import os
import subprocess
import sys
import uuid
from itertools import pairwise, zip_longest
from pathlib import Path

from maxout import LOOPS_PER_MINUTE, cases
from maxout_books import compare as compare_book
from maxout_compare import (
    TEMPO_ORDERS,
    command_changed,
    production_tempo,
    start_position,
)
from maxout_duel import CAPS, POLICY_FLAGS
from maxout_review import (
    collected,
    first_supply,
    harvest_windows,
    mineral_balance,
    production_readiness,
)
from native_match import BINARY, RUN_MATCH, publish_replay, replay_capture
from native_opening import IMAGE, PORT, SC2, SC2_HOME, sha256

from data.proto.ability_id import AbilityId

STEP = 4

# The computer launch parser consumes positional flags from right to left.
COMPUTER_FLAGS = (
    "gas",
    "expand",
    "twelve_pool",
    "rush_goal",
    "support_tech",
    "wait_for_support",
)


def policy_args(policy):
    return [
        f"--{flag.replace('_', '-')}" for flag in COMPUTER_FLAGS if policy.get(flag)
    ]


def verify(host, case, seed, limit, *, through_contact=False, through_limit=False):
    expected = {
        "requested": case["race"],
        "race": case["race"],
        "opponent_requested": case["opponent"],
        "difficulty": 1,
        "seed": seed,
        "loop_limit": limit,
        "caps": list(CAPS),
        "maxout": True,
    }
    if (
        any(host.get(key) != value for key, value in expected.items())
        or host.get("through_contact", False) is not through_contact
        or host.get("through_limit", False) is not through_limit
        or (through_limit and not through_contact)
        or any(
            bool(host.get(flag)) != case["policy"].get(flag, False)
            for flag in POLICY_FLAGS
        )
    ):
        raise ValueError("prefix run settings differ from the requested case")

    end = host["end_tick"]
    result = host["result"]
    contact = host["stats"].get("first_contact")
    if (
        type(end) is not int
        or not 0 <= end <= limit
        or end % STEP
        or result not in ("Contact", "Limit", "Maxed")
        or (through_limit and result != "Limit")
        or (result == "Limit" and end != limit)
        or (
            result == "Contact"
            and (through_contact or type(contact) is not int or contact != end)
        )
        or (not through_contact and result != "Contact" and contact is not None)
    ):
        raise ValueError("invalid prefix terminal result")

    frames = host["checkpoints"]
    stop = end if result == "Contact" else end + STEP
    if [frame["tick"] for frame in frames] != list(range(0, stop, STEP)):
        raise ValueError("expected complete four-loop checkpoints")
    if through_contact:
        if any(
            type(frame["enemy"]) is not int or frame["enemy"] < 0 for frame in frames
        ):
            raise ValueError("invalid enemy count in continued checkpoints")
        observed = next((frame["tick"] for frame in frames if frame["enemy"]), None)
        if (contact is not None and type(contact) is not int) or observed != contact:
            raise ValueError("first contact differs from the continued checkpoints")
    elif any(frame["enemy"] != 0 for frame in frames):
        raise ValueError("expected contact-free four-loop checkpoints")
    if result == "Maxed" and (frames[-1]["used"], frames[-1]["cap"]) != (200, 200):
        raise ValueError("Maxed requires a terminal 200/200 checkpoint")
    for key in ("unit_commands", "purchases"):
        if key not in host:
            raise ValueError(f"missing {key} trace, rebuild the prefix binary")
        ticks = [row["tick"] for row in host[key]]
        if ticks != sorted(ticks) or any(t < 0 or t >= end or t % STEP for t in ticks):
            raise ValueError(f"{key} outside the observed decision prefix")
    # A purchase must be present in the full command stream in the same order.
    commands = iter(host["unit_commands"])
    if not all(row in commands for row in host["purchases"]):
        raise ValueError("purchase receipt missing from command stream")


def first_difference(left, right, field, cutoff):
    rows = ([r for r in host[field] if r["tick"] < cutoff] for host in (left, right))
    for a, b in zip_longest(*rows):
        if a != b:
            tick = min(row["tick"] for row in (a, b) if row is not None)
            # Do not attribute a later command to the first changed tick.
            return {
                "tick": tick,
                "baseline": a if a and a["tick"] == tick else None,
                "candidate": b if b and b["tick"] == tick else None,
            }
    return None


def first_workers(frames, total, cutoff):
    # Each checkpoint is taken before the order. A single receipt can
    # cover more than one hall or Larva.
    counts = [frame["worker_orders"] for frame in frames if frame["tick"] < cutoff]
    counts.append(total)
    ticks = []
    for i, (start, end) in enumerate(pairwise(counts)):
        if end < start:
            raise ValueError("worker receipts went backwards")
        ticks.extend([i * STEP] * (end - start))
    return ticks[:4]


def purchase_window(host, start, stop):
    """Keep simultaneous starts and their producers separate in a shared time window."""
    orders = {}
    for row in host["purchases"]:
        if row["result"] != 1 or not start <= row["tick"] < stop:
            continue
        try:
            ability = AbilityId(row["ability"]).name
        except ValueError:
            ability = str(row["ability"])
        actors = orders.setdefault(ability, {})
        for tag in row["actors"]:
            actors.setdefault(str(tag), []).append(row["tick"])
    return orders


def expansion_window(left, right, start, cutoff):
    """Price both queues just before the first side pays for its next base."""
    sides = {"baseline": left, "candidate": right}
    ticks = {}
    for side, host in sides.items():
        hall = TEMPO_ORDERS[host["race"]][0].value
        ticks[side] = next((
            r["tick"] for r in host["purchases"]
            if start <= r["tick"] < cutoff and r["result"] == 1 and r["ability"] == hall
        ), None)
    if all(t is None for t in ticks.values()):
        return None

    # Comparing each side through its own payment would give the later
    # side extra mining time. Both banks here precede the same decision.
    tick = min(t for t in ticks.values() if t is not None)
    result = {"start": start, "decision_tick": tick, "cutoff_exclusive": cutoff}
    if None not in ticks.values():
        result["delay_loops"] = ticks["candidate"] - ticks["baseline"]
    for side, host in sides.items():
        frames = host["checkpoints"]
        purchases = purchase_window(host, start, tick)
        summary = {
            "order": ticks[side],
            "minerals": frames[tick // STEP]["minerals"],
            "starts": {
                name: sum(map(len, producers.values())) for name, producers in purchases.items()
            },
        }
        if "mineral_ledger" in host:
            interval = slice(start // STEP, tick // STEP)
            summary["spent"] = sum(
                mineral_balance(frame, row)[0]
                for frame, row in zip(frames[interval], host["mineral_ledger"][interval], strict=True)
            )
        result[side] = summary
    return result


def workforce(frames):
    """Use active workers for replay comparisons. Keep paid orders separate."""
    def at(supply):
        f = next((row for row in frames if row["used"] >= supply), None)
        if f is None or "hidden_workers" not in f:
            return None
        hidden = f["hidden_workers"]
        active = f["workers"] + hidden
        return {
            "tick": f["tick"],
            "used": f["used"],
            "active": active,
            "committed": f["workers_committed"] + hidden,
            "jobs": f.get("worker_jobs", f["workers_wanted"]) + hidden,
            "target": f["workers_wanted"] + hidden,
            "other_supply": f["used"] - active,
        }

    return {str(n): at(n) for n in (150, 180, 199, 200)}


def outcome(host):
    """Measure the whole contested run independently of the shared prefix."""
    frames = host["checkpoints"]
    # Keep every cap separate. An earlier delivery can shift a block to
    # the next cap, or hide it by starving a producer or the next base.
    capped = {}
    for frame in frames[:-1]:
        cap = frame["cap"]
        if frame["used"] >= cap and cap < 200:
            key = str(cap)
            capped[key] = capped.get(key, 0) + STEP
    result = {
        "result": host["result"],
        "end_tick": host["end_tick"],
        "end_supply": frames[-1]["used"],
        "first_supply": first_supply(host),
        "capped_loops_by_limit": capped,
        "readiness": production_readiness(host),
        "tempo": production_tempo(host),
        "workforce": workforce(frames),
        "supply_ticks": {
            str(n): next((f["tick"] for f in frames if f["used"] >= n), None)
            for n in (60, 100, 160, 180, 199, 200)
        },
        "minutes": {
            str(f["tick"] // LOOPS_PER_MINUTE): {
                field: f[field] for field in ("used", "workers_committed", "army")
            }
            for f in frames
            if f["tick"] and f["tick"] % LOOPS_PER_MINUTE == 0
        },
    }
    if host.get("through_limit"):
        samples = host["harvest"]["samples"]
        if [row[0] for row in samples] != [f["tick"] for f in frames]:
            raise ValueError("missing fixed-window harvest observation")
        result["collected"] = {
            "minerals": collected(samples, 5),
            "gas": collected(samples, 6),
        }
        reference = compare_book(host, host.get("opponent_requested"))
        if reference and reference["opening"]:
            result["opening"] = {
                "reference_book": reference["reference_book"],
                "play_book": host.get("play_book"),
                "release": host.get("book_release"),
                **reference["opening"],
            }
    return result


def sighting_window(left, right):
    """Compare production at the same ticks, even when the scout arrives earlier on one side."""
    sides = {"baseline": left, "candidate": right}
    first = min(
        (t for h in sides.values() if (t := h["stats"].get("first_contact")) is not None),
        default=None,
    )
    if first is None:
        return None

    def snapshot(tick):
        result = {"tick": tick}
        for name, host in sides.items():
            frames = host["checkpoints"]
            index = tick // STEP
            if index >= len(frames) or frames[index]["tick"] != tick:
                return None
            frame = frames[index]
            result[name] = {k: frame.get(k) for k in ("enemy", "army", "workers", "used", "cap")}
        return result

    # A contact-stop run ends before the sighting checkpoint. Never use
    # the previous tick or count a missing observation as an empty army.
    now = snapshot(first)
    if now is None:
        return None
    return {"first": now, "ten_seconds_later": snapshot(first + LOOPS_PER_MINUTE // 6)}


def compare(left, right, *, matching_start):
    cutoff = min(left["end_tick"], right["end_tick"])
    contact = any(
        host["result"] == "Contact" and host["end_tick"] == cutoff
        for host in (left, right)
    )
    frames = [
        [
            f
            for f in host["checkpoints"]
            if f["tick"] < cutoff or (f["tick"] == cutoff and not contact)
        ]
        for host in (left, right)
    ]
    common = None
    state = None
    decision = None
    for a, b in zip(*frames, strict=True):
        if a != b:
            fields = {
                key: [a.get(key), b.get(key)]
                for key in sorted(a.keys() | b.keys())
                if a.get(key) != b.get(key) or (key in a) != (key in b)
            }
            # Older traces only recorded workers_wanted. Adding the raw
            # job count must not invent a state or policy change at loop 0.
            if "worker_jobs" not in a or "worker_jobs" not in b:
                fields.pop("worker_jobs", None)
            # Matchplay records these planner outputs alongside observed counts.
            policy_fields = {
                key: fields.pop(key)
                for key in ("capacity", "expansion_action", "workers_wanted", "worker_jobs")
                if key in fields
            }
            if policy_fields and decision is None:
                decision = {"tick": a["tick"], "fields": policy_fields}
            if fields and state is None:
                state = {"tick": a["tick"], "fields": fields}
        if state is None:
            common = {key: a[key] for key in ("tick", "used", "cap", "workers", "minerals")}
        elif decision is not None:
            break

    receipt = first_difference(left, right, "purchases", cutoff)
    command = first_difference(left, right, "unit_commands", cutoff)
    # Match the construction model's 30-second horizon. An accepted
    # purchase is a start, not evidence that a unit finished training.
    followup = None
    if receipt:
        start = receipt["tick"]
        stop = min(start + LOOPS_PER_MINUTE // 2, cutoff)
        followup = {
            "start": start,
            "stop_exclusive": stop,
            "baseline": purchase_window(left, start, stop),
            "candidate": purchase_window(right, start, stop),
        }
        if left.get("through_contact") and right.get("through_contact"):
            followup["harvest"] = {
                "baseline": harvest_windows(left, start, cutoff=stop),
                "candidate": harvest_windows(right, start, cutoff=stop),
            }
    # Published observations are macro summaries, not complete simulation state.
    evidence = bool(
        command
        and command_changed(command["baseline"], command["candidate"])
        and matching_start
        and (state is None or command["tick"] < state["tick"])
    )
    # Checkpoint counters are captured before that loop's purchases. At contact
    # there is no checkpoint, so that arm's final counter counts the same prefix.
    worker_counts = [
        next(
            (
                frame["worker_orders"]
                for frame in host["checkpoints"]
                if frame["tick"] == cutoff
            ),
            host["stats"]["workers_ordered"],
        )
        for host in (left, right)
    ]
    return {
        "cutoff": cutoff,
        "cutoff_reason": "first_contact" if contact else "shorter_finish",
        "sighting_window": sighting_window(left, right),
        "first_contacts": {
            "baseline": left["stats"].get("first_contact"),
            "candidate": right["stats"].get("first_contact"),
        },
        "matching_start": matching_start,
        "first_state_difference": state,
        "first_policy_difference": decision,
        "first_command_difference": command,
        "first_receipt_difference": receipt,
        "purchase_window": followup,
        "expansion_window": (
            expansion_window(left, right, receipt["tick"], cutoff) if receipt else None
        ),
        "policy_evidence": evidence,
        "policy_evidence_basis": (
            "Different command on matching recorded pre-command state"
            if evidence
            else None
        ),
        "last_common_state": common,
        "sides": {
            label: {
                "capped_loops": sum(
                    min(STEP, cutoff - f["tick"])
                    for f in side
                    if f["cap"] < 200 and f["used"] >= f["cap"]
                ),
                "accepted_workers": count,
                "first_four_worker_orders": first_workers(side, count, cutoff),
                "last_checkpoint": (
                    {key: side[-1][key] for key in ("tick", "used", "cap", "workers")}
                    if side
                    else None
                ),
            }
            for label, side, count in zip(
                ("baseline", "candidate"), frames, worker_counts, strict=True
            )
        },
    }


def run(
    binary,
    map_path,
    replay,
    case,
    seed,
    limit,
    hashes,
    timeout=480,
    *,
    through_contact=False,
    through_limit=False,
    book=None,
):
    arena = map_path.parent.parent
    name = f"mothman-prefix-{uuid.uuid4().hex}"
    command = [
        "podman",
        "run",
        "--rm",
        "--name",
        name,
        "--network",
        "none",
        "--pull=never",
        "--workdir",
        SC2_HOME,
        "--entrypoint",
        "/bin/sh",
        "-v",
        f"{binary}:{BINARY}:ro",
        "-v",
        f"{map_path}:{SC2_HOME}/Maps/{map_path.name}:ro",
        IMAGE,
        "-c",
        RUN_MATCH,
        "native-match",
        SC2,
        PORT,
        map_path.name,
        case["race"],
        str(seed),
        *map(str, CAPS),
        case["opponent"],
        "1",
        str(limit),
        "--maxout",
        *policy_args(case["policy"]),
    ]
    if through_contact:
        command.append("--through-contact")
    if through_limit:
        command.append("--through-limit")
    if book:
        command.extend(["--play-book", book, "--study-from", str(STEP)])
    with replay_capture(command, replay, arena) as capture:
        try:
            process = subprocess.run(
                command, check=True, stdout=subprocess.PIPE, text=True, timeout=timeout
            )
        except (subprocess.TimeoutExpired, KeyboardInterrupt):
            subprocess.run(["podman", "rm", "--force", name], check=False, timeout=15)
            raise
        host = json.loads(process.stdout)
        if (host.get("play_book") or "").lower() != (book or "").lower():
            raise ValueError("opening book differs from requested setting")
        verify(host, case, seed, limit, through_contact=through_contact, through_limit=through_limit)
        if (sha256(binary), sha256(map_path)) != hashes:
            raise ValueError("executable or map changed during the prefix run")
        start = start_position(capture[0], host)
        return {
            "host": host,
            "start": start,
            "binary_sha256": hashes[0],
            "map_sha256": hashes[1],
            **publish_replay(*capture),
        }


def reuse_baseline(path, replay, case, seed, limit, hashes, *, through_contact, through_limit=False):
    """Reuse an unchanged control after checking its inputs and starting position."""
    row = json.loads(path.read_bytes())
    if row["host"].get("play_book"):
        raise ValueError("a book trial cannot be reused as an ordinary baseline")
    verify(row["host"], case, seed, limit, through_contact=through_contact, through_limit=through_limit)
    source = path.with_suffix(".SC2Replay")
    # JSON turns the replay coordinate pair into a list. Keep the same
    # representation as a fresh run when comparing the two starting bases.
    row["start"] = tuple(row["start"])
    if (
        (row["binary_sha256"], row["map_sha256"]) != hashes
        or Path(row["replay_path"]) != source
        or row["replay_sha256"] != sha256(source)
        or row["start"] != start_position(source, row["host"])
    ):
        raise ValueError("saved control differs from the requested inputs or replay")
    return {**row, **publish_replay(source, replay)}


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("baseline", type=Path)
    cli.add_argument("candidate", type=Path)
    cli.add_argument("archives", type=Path)
    cli.add_argument("map", type=Path)
    cli.add_argument("out", type=Path)
    cli.add_argument("--case", required=True)
    cli.add_argument("--seed", type=int, default=789)
    cli.add_argument("--candidate-book", help="test a named standard opening on the candidate only")
    cli.add_argument("--limit", type=int, default=26880, help="SC2 game loops")
    cli.add_argument(
        "--reuse-baseline", type=Path,
        help="reuse a verified baseline.json and its adjacent replay for another candidate",
    )
    cli.add_argument(
        "--through-contact",
        action="store_true",
        help="continue against the active computer until maxout or the loop limit",
    )
    cli.add_argument(
        "--through-limit",
        action="store_true",
        help="continue through contact and past 200 supply to the fixed loop limit",
    )
    args = cli.parse_args()
    if args.through_limit:
        args.through_contact = True
    if not 0 < args.seed < 2**32 or not 0 < args.limit < 2**32 or args.limit % STEP:
        cli.error(
            "seed and limit must be positive uint32 values and limit divisible by four"
        )
    case = next(
        (cell for cell in cases(args.archives) if cell["id"] == args.case), None
    )
    if case is None:
        cli.error("unknown case")
    binaries = args.baseline.resolve(), args.candidate.resolve()
    map_path = args.map.resolve()
    out = args.out.resolve()
    arena = map_path.parent.parent
    if any(":" in str(p) for p in (*binaries, map_path, out)) or not out.is_relative_to(
        arena
    ):
        cli.error("paths must contain no colon and output must be under the map arena")
    if any(not p.is_file() or not os.access(p, os.X_OK) for p in binaries):
        cli.error("both binaries must be executable files")
    if map_path.suffix != ".SC2Map" or not map_path.is_file():
        cli.error("expected an existing SC2Map file")
    out.mkdir(parents=True, exist_ok=True)
    labels = ("baseline", "candidate")
    reserved = [
        out / f"{label}.{suffix}"
        for label in labels
        for suffix in ("json", "SC2Replay")
    ]
    if any(os.path.lexists(path) for path in (*reserved, out / "comparison.json")):
        cli.error("output already contains prefix results")
    sys.path.append(str(arena / "pylibs"))
    map_hash = sha256(map_path)
    binary_hashes = [sha256(binary) for binary in binaries]
    results = []
    for label, binary, digest in zip(labels, binaries, binary_hashes, strict=True):
        if label == "baseline" and args.reuse_baseline:
            result = reuse_baseline(
                args.reuse_baseline.resolve(),
                out / "baseline.SC2Replay",
                case,
                args.seed,
                args.limit,
                (digest, map_hash),
                through_contact=args.through_contact,
                through_limit=args.through_limit,
            )
        else:
            result = run(
                binary,
                map_path,
                out / f"{label}.SC2Replay",
                case,
                args.seed,
                args.limit,
                (digest, map_hash),
                through_contact=args.through_contact,
                through_limit=args.through_limit,
                book=args.candidate_book if label == "candidate" else None,
            )
        (out / f"{label}.json").write_text(json.dumps(result, indent=2) + "\n")
        results.append(result)
    baseline, candidate = results
    report = {
        "experiment": (
            "difficulty-1 computer contested diagnostic"
            if args.through_contact
            else "difficulty-1 computer pre-contact diagnostic"
        ),
        "case": case,
        "seed": args.seed,
        "map": map_path.name,
        "map_sha256": map_hash,
        "starts": {
            label: row["start"] for label, row in zip(labels, results, strict=True)
        },
        **compare(
            baseline["host"],
            candidate["host"],
            matching_start=baseline["start"] == candidate["start"],
        ),
    }
    if args.through_contact:
        report["through_limit"] = args.through_limit
        report["outcomes"] = {
            label: outcome(row["host"]) for label, row in zip(labels, results, strict=True)
        }
    summary = json.dumps(report, indent=2)
    (out / "comparison.json").write_text(summary + "\n")
    print(summary)


if __name__ == "__main__":
    main()
