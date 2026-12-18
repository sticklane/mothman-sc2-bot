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

REDIRECT_LOOPS = 96
MOVE_GROUPS = ("no_main_move", "early_redirect", "other_main_move")
ARMS = ("baseline", "candidate")
WORKERS = {
    "sc2-def-dual-pvt-reaper-bio": b"Probe",
    "sc2-def-dual-tvt-reaper-bio": b"SCV",
    "sc2-def-dual-zvt-reaper-bio": b"Drone",
}


def timing(row, events, unit_tag, orders):
    """First recorded group move, even if it precedes the kill. Neither implies arrival."""
    worker = WORKERS[row["id"]]
    setup = row["two_base_setup"]
    main, natural = (setup[k]["xy"] for k in ("main", "natural"))
    away, home, reapers, deaths = set(), set(), set(), {}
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
            if unit == (1, worker):
                cohort = (
                    away if math.dist(natural, point) < math.dist(main, point) else home
                )
                cohort.add(tag)
            if unit == (2, b"Reaper"):
                reapers.add(tag)
    if (
        not away
        or len(away) != setup["natural"]["workers"]
        or len(home) != setup["main"]["workers"]
        or len(reapers) != 1
    ):
        raise ValueError("unexpected initial worker or Reaper count")
    death = deaths.get(next(iter(reapers)))
    home_attackers = set()
    first_main = {}
    redirects = {}
    first_group_redirect = None
    move = None
    recalls = []
    attacks = []
    # Keep a trace for workers that died. A recorded selection cannot prove
    # that the unit accepted the command or moved along a particular path.
    casualties = {tag: [] for tag in away if deaths.get(tag, 0) > row["start_loop"]}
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
        if code == (45, 0) and (death is None or tick <= death):
            home_attackers.update(selected & home)
        if death is not None and tick > death and code == (45, 0) and selected & home:
            attacks.append({"loop": tick, "point": xy, "tags": sorted(selected & home)})
        for tag in selected & casualties.keys():
            if tick <= deaths[tag]:
                casualties[tag].append({"loop": tick, "ability": code, "point": xy})
        if code != (42, 0) or not xy:
            continue
        active = {tag for tag in away & selected if tick <= deaths.get(tag, tick)}
        if math.dist(main, xy) < 6:
            if move is None and len(active) * 2 >= len(away):
                move = tick
            for tag in active:
                first_main.setdefault(tag, tick)
        elif math.dist(natural, xy) < math.dist(main, xy):
            # Separate selections at the same tick can send different groups
            # to different stops. Keep only the first reversal per worker.
            turning = {
                tag
                for tag in (active & first_main.keys()) - redirects.keys()
                if 0 < tick - first_main[tag] <= REDIRECT_LOOPS
            }
            for tag in turning:
                redirects[tag] = (tick, xy)
            if first_group_redirect is None and len(turning) >= 2:
                first_group_redirect = {
                    "loop": tick,
                    "point": xy,
                    "tags": sorted(turning),
                    "lost": len(turning & casualties.keys()),
                }

    # These are recorded point orders. A worker can die before another order
    # becomes possible, so the complement of a redirect is not a success.
    groups = {
        "no_main_move": away - first_main.keys(),
        "early_redirect": set(redirects),
        "other_main_move": first_main.keys() - redirects.keys(),
    }
    return {
        "main_workers_ordered_to_attack": len(home_attackers),
        "natural_moves": {
            name: {"workers": len(tags), "lost": len(tags & casualties.keys())}
            for name, tags in groups.items()
        },
        "first_group_redirect": first_group_redirect,
        "redirects": [
            {
                "tag": tag,
                "main_loop": first_main[tag],
                "redirect_loop": tick,
                "point": xy,
            }
            for tag, (tick, xy) in sorted(redirects.items())
        ],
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
    if row["id"] not in WORKERS:
        raise ValueError(f"expected a two-base Reaper exercise in {path}")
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
        "scenario": row["id"],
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
    scenarios = {p[a]["scenario"] for p in pairs for a in ARMS}
    if len(scenarios) != 1:
        raise ValueError("review each scenario separately")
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
            for k in (
                "workers_lost",
                "minerals_gathered",
                "net_econ_score",
                "main_workers_ordered_to_attack",
            )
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
        totals[arm]["natural_moves"] = {
            name: {
                key: sum(p[arm]["natural_moves"][name][key] for p in matched)
                if matched
                else None
                for key in ("workers", "lost")
            }
            for name in MOVE_GROUPS
        }
        totals[arm]["delays"] = [p[arm]["delay_loops"] for p in timed]
    return {
        "scenario": next(iter(scenarios)),
        "redirect_window_loops": REDIRECT_LOOPS,
        "matched": len(matched),
        "timed": len(timed),
        "both_killed_reaper": len(killed),
        "totals": totals,
        "pairs": pairs,
    }


def describe_redirect(group):
    if group is None:
        return "none"
    x, y = group["point"]
    return f"loop {group['loop']} to ({x:.1f}, {y:.1f}), {group['lost']} of {len(group['tags'])} lost"


def summary(report):
    """One line per played pair, including exclusions, followed by matched totals."""
    pairs = report["pairs"]
    yield f"{report['scenario']}   {report['matched']}/{len(pairs)} matched pairs"
    for arm in ARMS:
        yield f"{arm}  {pairs[0][arm]['snapshot']}"
    yield "Seed and spawn      Worker losses, baseline to candidate     Net economy change"
    for p in pairs:
        a, b = (p[arm] for arm in ARMS)
        label = f"{a['seed']} {a['spawn']}"
        if not p["matched"]:
            yield f"{label}   excluded, {p['comparison']}"
            continue
        delta = b["net_econ_score"] - a["net_econ_score"]
        yield f"{label}   {a['workers_lost']} to {b['workers_lost']}    {delta:+g}"
        old, new = (p[arm]["first_group_redirect"] for arm in ARMS)
        if old or new:
            yield (
                f"  First group redirect    baseline {describe_redirect(old)}"
                f"    candidate {describe_redirect(new)}"
            )
    if not report["matched"]:
        return
    yield "Matched totals and mean mining shares"
    for arm in ARMS:
        t = report["totals"][arm]
        yield (
            f"{arm}   {t['workers_lost']} workers lost, "
            f"{t['minerals_gathered']:g} minerals, {t['net_econ_score']:g} net economy"
        )
        yield (
            f"  Main mining {t['mean_main_mining_pct']}%, natural mining "
            f"{t['mean_natural_mining_pct']}%, {t['main_workers_ordered_to_attack']} "
            "main workers ordered to attack before or at the kill, or through the end if no kill"
        )
        for name, label in zip(
            MOVE_GROUPS,
            (
                "without a main-bound Move",
                f"redirected within {report['redirect_window_loops']} loops",
                "with other main-bound Moves",
            ),
        ):
            group = t["natural_moves"][name]
            if group["workers"]:
                yield f"  Natural workers {label}   {group['lost']} lost out of {group['workers']}"
            else:
                yield f"  No natural workers {label}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "folders", type=Path, nargs="+", help="series or individual pair directories"
    )
    parser.add_argument(
        "--summary",
        action="store_true",
        help="show game results and matched totals instead of JSON",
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
    report = aggregate([compare(p) for p in folders])
    print("\n".join(summary(report)) if args.summary else json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
