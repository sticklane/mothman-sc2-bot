"""Compare captured mineral defense drills and trace the first response to damage.

Movement is displacement in map tiles. A request is not evidence of intent or
of a successful escape. Count each original worker once per drill, even if
it takes damage repeatedly. Use one unchanged scenario catalog for both runs.
"""

import argparse
import json
from collections import Counter
from math import dist
from pathlib import Path

from drill_orders import observation
from observe_workers import WORKERS

GATHER = {295, 298, 1183, 3666}
HARVEST = GATHER | {296, 299, 1184, 3667}
RESPONSE = 24
FOLLOW = 20


def observe_return(event, tick, before, now):
    """Sample before applying commands sent on this tick."""
    if not now:
        event.update(end=tick, reason="lost")
        return
    if now[2] == 23:
        event.setdefault("observed_attack", tick)
    if now[0] < before[0]:
        event.setdefault("damage", tick)
    if min(len(now), len(before)) <= 4:
        event["cooldown_rises"] = None
    elif event["cooldown_rises"] is not None and now[4] > before[4]:
        event["cooldown_rises"].append(tick)
    event.update(end=tick, last_health=now[0], last_position=now[1])


def mining_restarts(sent, start, end, cohort):
    """Follow each original worker's first accepted Gather after a Move.

    A second Move can be necessary. Report its timing without assuming
    the worker finished a cargo trip, or that the gesture caused a loss.
    """
    moved = set()
    restarts = {}
    for tick in sorted(int(t) for t in sent if start <= int(t) <= end):
        for cmd in sent[str(tick)]:
            if cmd.get("result") != 1 or cmd.get("queued"):
                continue
            ability = cmd["ability"]
            for tag in cohort.intersection(cmd["units"]):
                if ability == 16:
                    moved.add(tag)
                    if tag in restarts:
                        event = restarts[tag]
                        event.setdefault("move_after_loops", tick - event["gather"])
                elif ability in GATHER and tag in moved and tag not in restarts:
                    restarts[tag] = {"tag": tag, "gather": tick}
    return [restarts[tag] for tag in sorted(restarts)]


def trace(frames, sent):
    """Track health plus shields, position, order, shields and cooldown."""
    start, previous = next(frames)
    cohort = set(previous)
    affected = {}
    last_exit = {}
    fighting = {}

    # Match the observed approach without relying on tags or enumeration
    # order. Include the first hit, before the worker can react to it.
    def sample(workers):
        return sorted(workers[tag] for tag in workers.keys() & cohort)

    approach = {0: sample(previous)}
    end = start
    for tick, current in frames:
        if tick <= end:
            raise ValueError("worker observations out of order")
        previous_tick, end = end, tick
        if not affected:
            approach[tick - start] = sample(current)
        for tag in sorted(previous.keys() & cohort):
            before = previous[tag]
            now = current.get(tag)
            if tag not in affected and (not now or now[0] < before[0]):
                affected[tag] = {
                    "tag": tag,
                    "hit": tick,
                    "response": None,
                    "previous_order": before[2],
                    "order_at_hit": now[2] if now else None,
                    "hit_position": now[1] if now else None,
                    "health_at_hit": now[0] if now else None,
                }
            if tag not in affected:
                continue
            item = affected[tag]
            if tag in fighting:
                observe_return(fighting[tag], tick, before, now)
                if not now:
                    del fighting[tag]
            if not now:
                item["lost"] = tick
                item["before_loss"] = {
                    "tick": previous_tick,
                    "order": before[2],
                    "health": before[0],
                    "position": before[1],
                    "workers": len(previous),
                    "workers_attacking": sum(u[2] == 23 for u in previous.values()),
                }
                continue
            if item["response"] and tick == item["issued"] + FOLLOW:
                item["displacement"] = round(dist(item["origin"], now[1]), 3)
                item["observed_order"] = now[2]
        for cmd in sent.get(str(tick), []):
            ability = cmd["ability"]
            for tag in set(cmd["units"]) & affected.keys() & current.keys():
                item = affected[tag]
                if cmd.get("result") != 1:
                    continue
                # An attack can arrive long after the first response window.
                # The recorded request establishes an order, not a hit.
                if ability in GATHER | {16}:
                    last_exit[tag] = tick
                    if tag in fighting:
                        fighting.pop(tag).update(reason="exit", exit_ability=ability)
                if ability == 23 and tag in last_exit and tick > last_exit[tag]:
                    hp, xy, order, *extra = current[tag]
                    shield, maximum = extra[0] if extra else (None, None)
                    attack = {
                        "tick": tick,
                        "last_exit": last_exit[tag],
                        "health": hp,
                        "position": xy,
                        "order_at_attack": order,
                        "shield": shield,
                        "max_shield": maximum,
                    }
                    # A repeated Attack can change targets mid-fight. Only
                    # another Move or Gather begins a distinct return.
                    if tag not in fighting:
                        event = dict(
                            attack,
                            end=tick,
                            reason="capture_end",
                            last_health=hp,
                            last_position=xy,
                            cooldown_rises=[] if len(current[tag]) > 4 else None,
                        )
                        item.setdefault("returns", []).append(event)
                        fighting[tag] = event
                    item.setdefault("first_attack_after_exit", attack)
                    if maximum and shield == 0:
                        item.setdefault("attack_without_shields", attack)
                if item["response"]:
                    if item["issued"] < tick <= item["issued"] + FOLLOW:
                        item.setdefault("next_command", [tick, ability])
                elif tick - item["hit"] <= RESPONSE and ability in GATHER | {16}:
                    item.update(
                        response="move" if ability == 16 else "gather",
                        issued=tick,
                        origin=current[tag][1],
                        health=current[tag][0],
                    )
        previous = current
    for tag, item in affected.items():
        item["alive"] = tag in previous
        if not item["response"]:
            item["response"] = (
                "incomplete"
                if end < item["hit"] + RESPONSE and item["alive"]
                else "none"
            )
    returns = [event for item in affected.values() for event in item.get("returns", [])]
    losses = [item for item in affected.values() if "lost" in item]
    return {
        "start": start,
        "mining_restarts": mining_restarts(sent, start, end, cohort),
        "return_orders": len(returns),
        "returns_with_observed_attack": sum("observed_attack" in e for e in returns),
        "returns_with_cooldown_rise": sum(bool(e["cooldown_rises"]) for e in returns),
        "returns_with_damage": sum("damage" in e for e in returns),
        "lost_during_return": sum(e["reason"] == "lost" for e in returns),
        "lost_after_return_exit": sum(
            bool(item.get("returns")) and item["returns"][-1]["reason"] == "exit"
            for item in losses
        ),
        "lost_without_worker_attack_order": sum(
            not item["before_loss"]["workers_attacking"] for item in losses
        ),
        "end": end,
        "workers": len(cohort),
        "approach": approach,
        "first_hit_elapsed": min(
            (v["hit"] - start for v in affected.values()), default=None
        ),
        "alive": len(cohort & previous.keys()),
        "harvesting": sum(previous[t][2] in HARVEST for t in cohort & previous.keys()),
        "first_damage": list(affected.values()),
        "workers_ordered_back_to_attack": sum(
            "first_attack_after_exit" in item for item in affected.values()
        ),
        "workers_ordered_back_without_shields": sum(
            "attack_without_shields" in item for item in affected.values()
        ),
    }


def return_context(units, position):
    """Report visible proximity. Distance alone cannot identify an attack target."""
    nearest = None
    battery = None
    for unit in units:
        if unit.display_type != 1 or unit.is_hallucination:
            continue
        gap = dist(position, (unit.pos.x, unit.pos.y))
        if unit.alliance == 4 and (nearest is None or gap < nearest["distance"]):
            nearest = {"type": unit.unit_type, "distance": gap}
        if (
            unit.alliance == 1
            and unit.unit_type == 1910  # Shield Battery
            and unit.is_powered
            and unit.build_progress >= 1
            and unit.energy > 0
            and (battery is None or gap < battery["distance"])
        ):
            battery = {"distance": gap, "energy": unit.energy}
    return {"nearest_visible_enemy": nearest, "nearest_powered_battery": battery}


def worker_ranges(folder, row):
    """Use the captured game version's worker weapons for melee drills."""
    for side in ("p1_start_types", "p2_start_types"):
        if not row.get(side) or set(row[side]) - {"probe", "drone", "scv"}:
            return {}
    path = folder / "data.pb"
    if not path.is_file():
        return {}
    from s2clientprotocol import sc2api_pb2 as sc

    data = sc.Response.FromString(path.read_bytes()).data
    return {
        u.unit_id: u.weapons[0].range
        for u in data.units
        if u.unit_id in WORKERS and len(u.weapons) == 1
    }


def worker_contact(units, ranges):
    """Measure geometric reach at this instant. Cooldown and orders can still prevent a hit."""
    teams = {1: [], 4: []}
    for u in units:
        if (u.alliance in teams and u.unit_type in WORKERS and u.display_type == 1
                and not u.is_hallucination and u.health > 0):
            if u.unit_type not in ranges:
                return None
            teams[u.alliance].append(u)

    def count(team, other):
        close = [
            u for u in team
            if any(dist((u.pos.x, u.pos.y), (e.pos.x, e.pos.y))
                   <= ranges[u.unit_type] + u.radius + e.radius for e in other)
        ]
        return dict(workers=len(team), hp=sum(u.health + u.shield for u in team),
                    in_range=len(close), hp_in_range=sum(u.health + u.shield for u in close))

    return dict(ours=count(teams[1], teams[4]), visible_enemy=count(teams[4], teams[1]))


def sample_line(samples, tick, units, workers):
    """Record the worker line when visible enemy counts change, including fog gaps."""
    visible = Counter(
        u.unit_type
        for u in units
        if u.alliance == 4 and u.display_type == 1 and not u.is_hallucination
    )
    if samples and visible == samples[-1]["visible_by_type"]:
        return
    samples.append(
        {
            "tick": tick,
            "visible_by_type": dict(visible),
            "workers": len(workers),
            "health_and_shields": sum(w[0] for w in workers.values()),
            "attacking": sum(w[2] == 23 for w in workers.values()),
            "harvesting": sum(w[2] in HARVEST for w in workers.values()),
        }
    )


class MiningTrips:
    """Observe cargo changes between samples for the original workers only."""

    def __init__(self, setup):
        self.halls = {name: data["xy"] for name, data in (setup or {}).items()}
        self.by_origin = {}
        self.origins = {}
        self.last_tick = None
        self.previous = {}

    def sample(self, tick, workers, loaded):
        # Credit the interval to the order visible at its beginning. A
        # worker returning across bases still belongs to its starting line.
        if self.last_tick is None:
            for tag, (_, xy, *_) in workers.items():
                home = min(
                    self.halls, key=lambda h: dist(xy, self.halls[h]), default="all"
                )
                self.origins[tag] = home
                stats = self.by_origin.setdefault(home, Counter())
                stats["workers"] += 1
                stats["initial_cargo"] += int(tag in loaded)
        else:
            elapsed = tick - self.last_tick
            for tag, (order, carrying) in self.previous.items():
                stats = self.by_origin[self.origins[tag]]
                stats["worker_loops"] += elapsed
                if not order:
                    stats["idle_loops"] += elapsed
                    if carrying:
                        stats["idle_loaded_loops"] += elapsed
                if tag not in workers:
                    stats["lost"] += 1
                    stats["loaded_before_loss"] += int(carrying)
                elif carrying and tag not in loaded:
                    stats["unloads"] += 1
                elif not carrying and tag in loaded:
                    stats["pickups"] += 1
        self.previous = {
            tag: (workers[tag][2], tag in loaded)
            for tag in (self.origins if self.last_tick is None else self.previous)
            if tag in workers
        }
        self.last_tick = tick

    def report(self):
        for stats in self.by_origin.values():
            for key in (
                "worker_loops", "idle_loops", "idle_loaded_loops", "lost",
                "loaded_before_loss", "pickups", "unloads",
            ):
                stats.setdefault(key, 0)
            stats["final_cargo"] = 0
        for tag, (_, carrying) in self.previous.items():
            self.by_origin[self.origins[tag]]["final_cargo"] += int(carrying)
        return self.by_origin


def review(path, row):
    root = path.parent / "replays" / row["duel_inputs"]
    (game,) = json.loads((root / "contacts.json").read_text())["games"]
    game["path"] = root / game["mid"]
    sent = json.loads((game["path"] / "sent.json").read_text())

    line = []
    ranges = worker_ranges(game["path"], row)
    melee = []
    trips = MiningTrips(row.get("two_base_setup"))

    def frames():
        for tick in game["wire_ticks"]:
            if row["start_loop"] <= tick <= row["end_loop"]:
                units = observation(game, tick).observation.raw_data.units
                workers = {
                    u.tag: (
                        u.health + u.shield,
                        (u.pos.x, u.pos.y),
                        u.orders[0].ability_id if u.orders else 0,
                        (u.shield, u.shield_max),
                        u.weapon_cooldown,
                    )
                    for u in units
                    if u.alliance == 1 and u.unit_type in WORKERS
                }
                # Regular and rich mineral cargo buffs, independent of orders.
                loaded = {
                    u.tag
                    for u in units
                    if u.tag in workers and (271 in u.buff_ids or 272 in u.buff_ids)
                }
                trips.sample(tick, workers, loaded)
                sample_line(line, tick, units, workers)
                if ranges:
                    contact = worker_contact(units, ranges)
                    if contact is not None:
                        melee.append(dict(tick=tick, **contact))
                yield tick, workers

    result = trace(frames(), sent)
    if (
        result["start"] != row["start_loop"]
        or result["end"] != row["end_loop"]
        or not result["workers"]
        or result["workers"] - result["alive"] != row["workers_lost"]
    ):
        raise ValueError(f"{root}: incomplete worker capture or losses disagree")
    # Read each relevant snapshot once, even for a group command.
    returns = {}
    for item in result["first_damage"]:
        events = list(item.get("returns", []))
        for key in ("first_attack_after_exit", "attack_without_shields", "before_loss"):
            if key in item:
                events.append(item[key])
        for event in events:
            returns.setdefault(event["tick"], []).append(event)
    for tick, events in returns.items():
        units = observation(game, tick).observation.raw_data.units
        for event in events:
            event.update(return_context(units, event["position"]))
    return dict(
        result,
        source=str(path),
        line_at_enemy_count_change=line,
        worker_contact=melee,
        mining_by_origin=trips.report(),
        minerals=row["minerals_gathered"],
        passed=row["win_type"] == "econ_pass",
    )


def index(paths):
    rows = {}
    for path in paths:
        run = json.loads(path.read_text())
        for row in run["scenarios"]:
            if row.get("scoring_mode") != "mineral-defense":
                continue
            key = row["id"], row["duel_seed"]
            if key in rows or key[1] is None:
                raise ValueError(f"duplicate or unseeded drill {key}")
            rows[key] = run, path, row
    return rows


def approach_difference(left, right):
    """Flag drift before a reactive escape could account for a changed outcome."""
    reasons = {}
    if left["start"] != right["start"]:
        reasons["release_loop"] = [left["start"], right["start"]]
    if left["first_hit_elapsed"] != right["first_hit_elapsed"]:
        reasons["first_hit_timing"] = [
            left["first_hit_elapsed"],
            right["first_hit_elapsed"],
        ]
    a, b = left["approach"], right["approach"]
    for elapsed in sorted(a.keys() | b.keys()):
        if elapsed not in a or elapsed not in b:
            # The earlier hit ends that side's sample.
            if elapsed <= min(max(a), max(b)):
                reasons["missing_sample_at"] = elapsed
            break
        if a[elapsed] != b[elapsed]:
            reasons["worker_state_at"] = elapsed
            break
    return reasons


def verified_opening(row):
    """Check conditions at release, before either controller can change the approach."""
    setup = row.get("mining_setup") or {}
    line = row.get("mining_line") or {}
    return bool(
        line.get("standard") and line.get("all_mining")
        and setup.get("errors") == []
        and setup.get("seed") is not None and setup["seed"] == row.get("duel_seed")
        and setup.get("loop") is not None
        and setup["loop"] == line.get("loop") == row.get("start_loop")
        and setup.get("dispatch") and setup.get("attackers") and setup.get("defenders")
        and len(setup.get("miners", [])) == line.get("workers")
    )


def compare(before, after):
    pairs, skipped = [], []
    for key in sorted(before.keys() | after.keys()):
        if key not in before or key not in after:
            skipped.append([key, "missing arm"])
            continue
        a, b = before[key], after[key]
        fields = ("map", "engine", "opponent_mode")
        setup = (
            "p1_start_xy",
            "p1_start_types",
            "p2_start_types",
            "allow_macro",
            "pass_net_econ_min",
        )
        diff = [k for k in fields if a[0][k] != b[0][k]]
        diff.extend(k for k in setup if a[2][k] != b[2][k])
        for field in ("p1_upgrades", "p2_upgrades"):
            if sorted(a[2].get(field) or []) != sorted(b[2].get(field) or []):
                diff.append(field)
        if a[2].get("p2_worker_micro", "brawl") != b[2].get("p2_worker_micro", "brawl"):
            diff.append("p2_worker_micro")
        if diff or not a[2]["p1_start_xy"]:
            skipped.append([key, diff or ["unknown start"]])
            continue
        mining = [side[2].get("mining_setup") for side in (a, b)]
        if (mining[0] is None) != (mining[1] is None):
            skipped.append([key, ["different mining protocols"]])
            continue
        left, right = review(*a[1:]), review(*b[1:])
        differences = approach_difference(left, right)
        if mining[0] is not None:
            x, y = mining
            if x["errors"] or y["errors"]:
                differences["setup_errors"] = [x["errors"], y["errors"]]
            fields = sorted(k for k in x.keys() | y.keys() if x.get(k) != y.get(k))
            if fields:
                differences["mining_setup"] = fields
        del left["approach"], right["approach"]
        pairs.append(
            {
                "id": key[0],
                "seed": key[1],
                "spawn": a[2]["p1_start_xy"],
                "before": left,
                "after": right,
                "matched_opening": verified_opening(a[2]) and verified_opening(b[2])
                and mining[0] == mining[1],
                "approach_differences": differences,
            }
        )
    matched = [p for p in pairs if p["matched_opening"]]
    return {
        "totals": totals(pairs),
        "matched_openings": len(matched),
        "matched_totals": totals(matched),
        "skipped": skipped,
        "pairs": pairs,
        "pairs_with_approach_differences": sum(
            bool(p["approach_differences"]) for p in pairs
        ),
    }


def totals(pairs):
    return {
        arm: {
            k: sum(p[arm][k] for p in pairs)
            for k in (
                "workers",
                "alive",
                "harvesting",
                "minerals",
                "passed",
                "workers_ordered_back_to_attack",
                "workers_ordered_back_without_shields",
                "return_orders",
                "returns_with_observed_attack",
                "returns_with_cooldown_rise",
                "returns_with_damage",
                "lost_during_return",
                "lost_after_return_exit",
                "lost_without_worker_attack_order",
            )
        }
        for arm in ("before", "after")
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for flag in ("--before", "--after"):
        parser.add_argument(
            flag, type=Path, nargs="+", required=True, help="arena.json files"
        )
    args = parser.parse_args()
    print(json.dumps(compare(index(args.before), index(args.after)), indent=2))
