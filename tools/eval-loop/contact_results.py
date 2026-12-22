"""Audit generated drills against their source. Keep this apart from validation."""

import argparse
import json
from pathlib import Path

from choice_contacts import WINDOW
from choice_coverage import roster, signals
from choice_report import ability_rows, complete_window, write_csv
from drill_choices import availability, compatible, local_file
from drill_orders import observation


def audit(source, row):
    reasons = []
    for side in ("own", "enemy"):
        if roster(row[side]) != source[side]:
            reasons.append(side + "_roster")
    if not compatible(row, {k: source[k].split() for k in ("upgrades", "opposing")}):
        reasons.append("research")
    if not complete_window(row):
        reasons.append("orders_or_clock")
    ev = row["evidence"] or {}
    if ev and abs(ev["gap"] - float(source["gap"])) > 4:
        reasons.append("distance")
    return {
        "drill": row["name"],
        "patch": source["patch"],
        "game": source["game"],
        "tick": source["tick"],
        "side": source["side"],
        "our_loop": row["tick"],
        "check": " ".join(reasons),
        "own": source["own"],
        "enemy": source["enemy"],
        "pro_gap": source["gap"],
        "our_gap": ev.get("gap"),
        "pro_arc": source["arc"],
        "our_arc": ev.get("arc"),
        "pro_signals": source["signals"],
        "our_signals": " ".join(sorted(signals(row))) if complete_window(row) else None,
        "pro_deaths": source["deaths"],
        "our_deaths": row["after"] and row["after"]["deaths"],
        "winner": row["outcome"],
        "end_reason": row["end_reason"],
    }


def health(game, row, start, observe=observation):
    """Follow starting units in player vision. Never zero a disappearing unit."""
    initial = (row.get("fight_snapshots") or {}).get("start") or {}
    units = {}
    if initial.get("loop") != start or initial.get("p2_source") != "owner":
        return units
    for side in ("p1", "p2"):
        for u in initial[side]:
            units[u["tag"]] = {
                "drill": row["id"],
                "side": side,
                "tag": u["tag"],
                "unit": u["type"],
                "start": start,
                "hp": u["hp"],
                "shields": u["shield"],
                "last_seen": None,
                "max_observed_drop": None,
                "sample": None,
                "hp_after": None,
                "shields_after": None,
            }
    stop = next((t for t in game["wire_ticks"] if t >= start + WINDOW), None)
    for tick in game["wire_ticks"]:
        if not start <= tick <= row["end_loop"]:
            continue
        for u in observe(game, tick).observation.raw_data.units:
            if u.tag not in units or u.display_type != 1:
                continue
            r = units[u.tag]
            r["last_seen"] = tick
            drop = r["hp"] + r["shields"] - u.health - u.shield
            r["max_observed_drop"] = max(r["max_observed_drop"] or 0, round(drop, 2))
            if tick == stop:
                r.update(sample=tick, hp_after=u.health, shields_after=u.shield)
    return units


def run(sources, report, replays, out):
    results = json.loads(report.read_text())["scenarios"]
    captures = {}
    for path in replays.glob("*.inputs-*/contacts.json"):
        for g in json.loads(path.read_text())["games"]:
            if g["side"] != 1 or g["name"] not in sources:
                continue
            if g["name"] in captures:
                raise ValueError("Duplicate player capture for " + g["name"])
            captures[g["name"]] = (g, path.parent)
    rows = []
    samples = []
    for result in results:
        name = result["id"]
        g, folder = captures[name]
        if (
            g["start"] != result["start_loop"]
            or g["wire_ticks"][-1] < result["end_loop"]
        ):
            raise ValueError("Capture clock mismatch for " + name)
        replay = folder.with_name(folder.name.partition(".inputs-")[0] + ".SC2Replay")
        clip = dict(
            g,
            report=str(report),
            replay=str(replay),
            key=g["sha"],
            end=result["end_loop"],
            race=result["race"],
            enemy=result["enemy_race"],
            result=result["winner"],
            reason=result["end_reason"],
            fronts=[],
            collection="Contact",
            center=[result["arena_cx"], result["arena_cy"]],
            p1=result["p1_start_types"],
            p2=result["p2_start_types"],
        )
        row = local_file((clip, None))[0]
        if g["mid"] != g["sha"] + "-1":
            raise ValueError("Unexpected capture directory")
        units = health(dict(g, path=folder / g["mid"]), result, row["tick"])
        samples.extend(units.values())
        tags = [t for t, u in units.items() if u["side"] == "p1"]
        # Scope offers to the combatants, excluding distant production buildings.
        row["availability"] = availability(result, {"starting_tags": [tags]})
        rows.append(row)
    if len(rows) != len(sources) or {r["name"] for r in rows} != set(sources):
        raise ValueError("Need one result per source contact")
    out.mkdir(exist_ok=True, parents=True)
    write_csv(out / "contact_results.csv", (audit(sources[r["name"]], r) for r in rows))
    write_csv(out / "abilities.csv", ability_rows(rows))
    write_csv(out / "units.csv", samples)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("sources", "report", "replays", "out"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    run(json.loads(args.sources.read_text()), args.report, args.replays, args.out)
