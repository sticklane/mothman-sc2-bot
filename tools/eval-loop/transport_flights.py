"""Create loaded approach drills and measure flights in captured player observations."""

import argparse
import json
import math
from pathlib import Path

from drill_orders import observation, plan

# Local x runs from the defending town hall toward the front of the main.
# Each entry specifies the transport offset, defender count and defender offset.
CASES = (
    ("far", "ro02", 27, 0, 0),
    ("near", "ro02", 9, 1, 3),
    ("intercept", "ro02", 27, 1, 18),
    ("covered", "ro02", 27, 2, 3),
    ("marine", "ro24", 27, 1, 18),
    ("queen", "ro01", 27, 1, 3),
)


# Shift the entry route without moving the defender or the mineral line.
OFFSETS = {"far": (-4, 5), "near": (3, 3), "intercept": (2, -4),
           "covered": (-2, 5), "marine": (-4, -4), "queen": (-5, 3)}


def build(out, shifted=False, *, landing=False):
    path = Path(__file__).resolve().parents[1] / "arena-scenarios.json"
    source = json.loads(path.read_text())["scenarios"]
    rows = []
    for name, code, distance, count, guard in CASES:
        dx, dy = OFFSETS[name] if shifted else (0, 0)
        suffix = "-offset" if shifted else ""
        original, = [r for r in source if f"-{code}-" in r["id"]]
        transport, = original["p1_loaded_transports"]
        workers, defender = original["p2_units"]
        units = [workers]
        if count:
            units.append([defender[0], count, guard, 0.0])
        rows.append(dict(original, id="flight-" + name + suffix, description="Loaded transport approach " + name,
                         max_loops=372, fast_core=False, p2_units=units,
                         p1_loaded_transports=[dict(transport, dx=distance + dx, dy=dy)]))
    if landing:
        if not shifted:
            raise ValueError("landing controls use the shifted entry")
        marine, = [row for row in rows if row["id"] == "flight-marine-offset"]
        workers, defender = marine["p2_units"]
        rows = [marine]
        for name, n, x, y in (("pair", 2, 18, -4), ("near", 1, 8, -1),
                              ("none", 0, 0, 0), ("pack", 4, 18, 0),
                              ("left", 1, 15, -7), ("rear", 1, 15, 6)):
            guards = [[defender[0], n, x, y]] if n else []
            rows.append(dict(marine, id="entry-" + name, p2_units=[workers, *guards]))
    out.mkdir(exist_ok=True, parents=True)
    (out / "cases.json").write_text(json.dumps(dict(schema_version=3, scenarios=rows)))
    starts = {r["id"]: [33.5, 138.5] for r in rows}
    (out / "starts.json").write_text(json.dumps(starts))


def measure(game):
    start = game["start"]
    result = dict(id=game["name"], boost=None, first_exit=None, empty=None, ship_lost=None,
                  first_worker_order=None, first_defender_order=None)
    for tick in game["ticks"]:
        if tick < start:
            continue
        units = observation(game, tick).observation.raw_data.units
        if tick == start:
            ship, = [u for u in units if u.alliance == 1 and u.unit_type == 54]
            base, = [u for u in units if u.alliance == 4 and u.unit_type in (59, 86, 100, 101)]
            tag = ship.tag
            target = (base.pos.x, base.pos.y)
            cargo = {u.tag for u in ship.passengers}
            if not cargo:
                raise ValueError("expected confirmed passengers at release")
            result.update(start_xy=[ship.pos.x, ship.pos.y], start_hp=ship.health,
                          passengers=sorted(u.unit_type for u in ship.passengers))
        elapsed = tick - start
        own = {u.tag: u for u in units if u.alliance == 1}
        # Only a current, targeted attack against an observed unit counts.
        # The order can persist across observations and does not prove a hit.
        foes = {u.tag: u.unit_type for u in units if u.alliance == 4}
        for passenger in sorted(cargo):
            orders = getattr(own.get(passenger), "orders", ())
            if orders and orders[0].ability_id in (23, 3674):
                target_type = foes.get(orders[0].target_unit_tag)
                if target_type in (45, 84, 104) and result["first_worker_order"] is None:
                    result["first_worker_order"] = elapsed
                if target_type in (74, 126) and result["first_defender_order"] is None:
                    result["first_defender_order"] = elapsed
            if passenger in own and result["first_exit"] is None:
                pos = own[passenger].pos
                result.update(first_exit=elapsed, exit_to_hall=round(math.dist((pos.x, pos.y), target), 2))
        if tag not in own:
            if result["ship_lost"] is None:
                result["ship_lost"] = elapsed
            continue
        ship = own[tag]
        if 89 in ship.buff_ids and result["boost"] is None:
            result["boost"] = elapsed
        if not ship.passengers and ship.cargo_space_taken == 0 and result["empty"] is None:
            result["empty"] = elapsed
        result.update(last_hp=ship.health, cargo_remaining=ship.cargo_space_taken)
    return result


def review(folder):
    outcomes = {}
    for line in (folder / "results.jsonl").read_text().splitlines():
        row = json.loads(line)
        if row["id"] in outcomes:
            raise ValueError("one trial per layout and folder is required")
        outcomes[row["id"]] = row
    expected = {r["id"] for r in json.loads((folder / "cases.json").read_text())["scenarios"]}
    if expected != set(outcomes):
        raise ValueError("incomplete or mismatched results")
    for file in sorted((folder / "replays").glob("*.inputs-*/contacts.json")):
        row, = json.loads(file.read_text())["games"]
        game, = plan(file.parent, None, "Terran", 4, row["wire_ticks"][-1])["games"]
        record = measure(game)
        result = outcomes.pop(record["id"])
        yield dict(record, workers=result["enemy_workers_killed"], own_loss=result["p1_lost_val"],
                   enemy_loss=result["p2_lost_val"], build=result["rev_id"])
    if outcomes:
        raise ValueError(f"missing captures for {sorted(outcomes)}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["build", "shift", "landing", "review"])
    parser.add_argument("folder", type=Path)
    args = parser.parse_args()
    if args.action != "review":
        build(args.folder, args.action != "build", landing=args.action == "landing")
    else:
        for report in review(args.folder):
            print(json.dumps(report))
