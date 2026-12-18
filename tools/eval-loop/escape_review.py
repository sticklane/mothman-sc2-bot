"""Review move timing and outcomes from parallel_practice.py experiment directories."""

import argparse
import json
import math
import sys
from pathlib import Path

from clips import _streams
from loop import read, sha
from production_commands import read_tracker, selected_orders
from tactics import summarize

ARMS = ("baseline", "candidate")
SCENARIO = "sc2-def-dual-pvt-reaper-bio"


def timing(row, events, unit_tag, orders):
    """First recorded group move, even if it precedes the kill. Neither implies arrival."""
    setup = row["two_base_setup"]
    main, natural = (setup[k]["xy"] for k in ("main", "natural"))
    probes, home, reapers, deaths = set(), set(), set(), {}
    for e in events:
        if "m_unitTagIndex" not in e:
            continue
        tag = unit_tag(e["m_unitTagIndex"], e["m_unitTagRecycle"])
        tick = e["_gameloop"]
        if e["_event"].endswith("SUnitDiedEvent"):
            deaths[tag] = tick
        elif e["_event"].endswith("SUnitBornEvent") and 0 < tick <= row["start_loop"]:
            point = e["m_x"], e["m_y"]
            unit = e["m_controlPlayerId"], e["m_unitTypeName"]
            if unit == (1, b"Probe"):
                cohort = (
                    probes
                    if math.dist(natural, point) < math.dist(main, point)
                    else home
                )
                cohort.add(tag)
            if unit == (2, b"Reaper"):
                reapers.add(tag)
    if (
        not probes
        or len(probes) != setup["natural"]["workers"]
        or len(home) != setup["main"]["workers"]
        or len(reapers) != 1
    ):
        raise ValueError("unexpected initial worker or Reaper count")
    death = deaths.get(next(iter(reapers)))
    move = None
    recalls = []
    attacks = []
    # Keep a trace for workers that died. A recorded selection cannot prove
    # that the unit accepted the command or moved along a particular path.
    casualties = {tag: [] for tag in probes if deaths.get(tag, 0) > row["start_loop"]}
    for tick, selected, event in orders:
        if tick < row["start_loop"]:
            continue
        ability = event.get("m_abil") or {}
        point = event["m_data"].get("TargetPoint")
        xy = [point["x"] / 4096, point["y"] / 4096] if point else None
        code = (ability.get("m_abilLink"), ability.get("m_abilCmdIndex"))
        # Record the order separately from its effect. Workers can die
        # during Recall and a later attack can be a legitimate response.
        if code == (717, 0) and xy:
            recalls.append({"loop": tick, "point": xy})
        if death is not None and tick > death and code == (45, 0) and selected & home:
            attacks.append({"loop": tick, "point": xy, "tags": sorted(selected & home)})
        for tag in selected & casualties.keys():
            if tick <= deaths[tag]:
                casualties[tag].append({"loop": tick, "ability": code, "point": xy})
        if (
            move is None
            and len(probes & selected) * 2 >= len(probes)
            and code == (42, 0)
            and xy
            and math.dist(main, xy) < 6
        ):
            move = tick
    return {
        "recall_orders": recalls,
        "main_attacks_after_kill": attacks if death is not None else None,
        "natural_casualties": [
            {"tag": tag, "death": deaths[tag], "orders": casualties[tag]}
            for tag in sorted(casualties, key=lambda t: (deaths[t], t))
        ],
        "reaper_death": death,
        "move": move,
        "delay_loops": None if move is None or death is None else move - death,
    }


def review(path):
    report = read(path)
    (row,) = report["scenarios"]
    if row["id"] != SCENARIO:
        raise ValueError(f"expected {SCENARIO} in {path}")
    (replay,) = (path.parent / "replays").rglob("*.SC2Replay")
    digest = sha(replay)
    if report.get("replay_sha256", digest) != digest:
        raise ValueError(f"replay changed at {replay}")
    with _streams(replay) as (archive, _, protocol):
        tracker = list(
            protocol.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            )
        )
        user, _ = read_tracker(tracker, 1, protocol.unit_tag)
        game = protocol.decode_replay_game_events(
            archive.read_file("replay.game.events")
        )
        trace = timing(row, tracker, protocol.unit_tag, selected_orders(game, user, []))
    return {
        **trace,
        "replay": str(replay),
        "sha256": digest,
        "snapshot": report["rev_id"],
        "seed": row["duel_seed"],
        "spawn": row["p1_start_xy"],
        "start_loop": row["start_loop"],
        "workers_lost": row["workers_lost"],
        "minerals_gathered": row["minerals_gathered"],
        "net_econ_score": row["net_econ_score"],
        "main_mining_pct": row["two_base"]["main"]["mining_uptime_pct"],
        "natural_mining_pct": row["two_base"]["natural"]["mining_uptime_pct"],
    }


def compare(folder):
    control, candidate = [folder / arm / "arena.json" for arm in ARMS]
    (result,) = summarize(candidate, control)
    return {
        "folder": str(folder),
        "matched": result["delta"] is not None,
        "comparison": result["comparison"],
        "baseline": review(control),
        "candidate": review(candidate),
    }


def aggregate(pairs):
    seen = set()
    revisions = set()
    for pair in pairs:
        revisions.add(tuple(pair[arm]["snapshot"] for arm in ARMS))
        for arm in ARMS:
            digest = pair[arm]["sha256"]
            if digest in seen:
                raise ValueError(f"reused replay in {pair['folder']}")
            seen.add(digest)
    if len(revisions) != 1 or len(set(next(iter(revisions)))) != 2:
        raise ValueError("expected a single pair of distinct revisions")
    matched = [p for p in pairs if p["matched"]]
    timed = [p for p in matched if all(p[a]["delay_loops"] is not None for a in ARMS)]
    killed = [
        p
        for p in matched
        if all(p[a]["main_attacks_after_kill"] is not None for a in ARMS)
    ]
    totals = {}
    for arm in ARMS:
        totals[arm] = {
            k: sum(p[arm][k] for p in matched) if matched else None
            for k in ("workers_lost", "minerals_gathered", "net_econ_score")
        }
        for site in ("main", "natural"):
            key = f"{site}_mining_pct"
            totals[arm][f"mean_{key}"] = (
                round(sum(p[arm][key] for p in matched) / len(matched), 2)
                if matched
                else None
            )
        totals[arm]["recall_orders"] = (
            sum(len(p[arm]["recall_orders"]) for p in matched) if matched else None
        )
        totals[arm]["main_attacks_after_kill"] = (
            sum(len(p[arm]["main_attacks_after_kill"]) for p in killed)
            if killed
            else None
        )
        totals[arm]["delays"] = [p[arm]["delay_loops"] for p in timed]
    return {
        "matched": len(matched),
        "timed": len(timed),
        "both_killed_reaper": len(killed),
        "totals": totals,
        "pairs": pairs,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "folders", type=Path, nargs="+", help="series or individual pair directories"
    )
    args = parser.parse_args()
    sys.path.append(str(Path.home() / "sc2-local-arena/pylibs"))
    folders = []
    for path in args.folders:
        manifest = path / "pairs.json"
        if manifest.exists():
            folders.extend(Path(p["folder"]) for p in read(manifest))
        else:
            folders.append(path)
    print(json.dumps(aggregate([compare(p) for p in folders]), indent=2))


if __name__ == "__main__":
    main()
