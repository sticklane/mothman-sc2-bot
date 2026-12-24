"""Recreate a mineral-line Oracle attack with a real Pulsar Beam in SC2."""

import argparse
import json
from collections import Counter
from math import dist
from pathlib import Path

from assault_study import frames, replay, score
from duel_review import lobby_seed
from native_duel import run_duel, validate_front_evidence
from native_opening import resolve_map, sha256

MAP = "PersephoneAIE_v4.SC2Map"
LIMIT = 1400
CONTACT = 160
# Local replay edfcaed1, Mothman-PC vs Thssprtssbt. The Stalker was at
# (93,97) at loop 4800 and the Oracle at (34,149) at 5040. The actual
# approach is unknown between samples. Test two different approaches.
CASES = {
    "forward": ("Protoss", (74, 1, 93, 97)),
    "spearhead": ("Protoss", (74, 4, 93, 97)),
    "ramp": ("Protoss", (74, 1, 57, 130)),
    "home": ("Protoss", (74, 1, 39, 145)),
    # SKillous on Alcyone, aedd9746 at loop 6000. Move the cluster
    # relative to this Nexus and let the bot decide whether to stay.
    "four": ("Protoss", (74, 4, 34, 143)),
    "split": ("Protoss", (74, 1, 34, 143), (74, 1, 41, 149)),
    "split-ramp": ("Protoss", (74, 1, 34, 143), (74, 1, 57, 130)),
    "trio": ("Terran", (48, 3, 34, 143)),
    "reinforced": ("Terran", (48, 5, 34, 143)),
    # Clem on Amphion (6a0cdbd8) had a Marine and Cyclone near home.
    # Vary support position without changing the three-Marine defense.
    "reserve": ("Terran", (48, 3, 34, 143), (48, 1, 41, 149)),
    "reserve-ramp": ("Terran", (48, 3, 34, 143), (48, 1, 57, 130)),
    "cyclone": ("Terran", (48, 3, 34, 143), (692, 1, 41, 149)),
    "cyclone-ramp": ("Terran", (48, 3, 34, 143), (692, 1, 57, 130)),
    # Cure on Alcyone (b56ab4e0). A burrowed mine killed the Oracle.
    # A Viking was sampled nearby. Test its contribution separately.
    "mine": ("Terran", (500, 1, 34, 143)),
    "mine-viking": ("Terran", (500, 1, 34, 143), (35, 1, 42, 148)),
    "mobile-mine": ("Terran", (498, 1, 34, 143), (35, 1, 42, 148)),
    "viking": ("Terran", (35, 1, 42, 148)),
    "patrol": ("Terran", (48, 4, 34, 143)),
    "marines": ("Terran", (48, 4, 93, 97)),
    "probes": ("Protoss",),
    "scvs": ("Terran",),
    "drones": ("Zerg",),
}


def scenario(case, flank, focus=False):
    home = [37.5, 145.5]
    front = []

    def place(tick, ally, kind, count, x, y):
        front.append(
            {
                "tick": tick,
                "ally": ally,
                "kind": kind,
                "count": count,
                "dx": x - home[0],
                "dy": y - home[1],
            }
        )

    for force in CASES[case][1:]:
        place(100, True, *force)
    place(CONTACT, False, 495, 1, *((26, 149) if flank else (35, 135)))
    return {
        "home": home,
        "natural": [34, 149],
        "focus": focus,
        "advance": True,
        "waves": [],
        "front": front,
    }


def beam_state(samples, tag):
    """Keep gaps in vision separate from observed changes to Pulsar Beam."""
    previous = None
    seen_on = []
    off = []
    spent = []
    for frame in samples:
        tick = frame["tick"]
        state = next((u for u in frame.get("oracles", []) if u[0] == tag), None)
        if not state:
            previous = None
            continue
        _, active, energy = state
        if active:
            seen_on.append([tick, energy])
        if previous and previous[1] and tick == previous[0] + 4:
            if active:
                spent.append(previous[2] - energy)
            else:
                off.append(tick)
        previous = tick, active, energy
    if not seen_on:
        return None
    return {
        "first_active": seen_on[0],
        "last_active": seen_on[-1],
        "observed_off": off,
        "intervals": len(spent),
        "energy_per_four_loops": [min(spent), max(spent)] if spent else None,
    }


def reload_steps(samples, tags, attacker):
    """Measure displacement while the squad and the raider are both visible."""
    events = []
    pending = {}
    last = {}
    for frame in samples:
        tick = frame["tick"]
        units = {u[0]: u for u in frame["units"] if not u[1] and u[0] in tags}
        raid = next((u for u in frame["units"] if u[1] and u[0] == attacker), None)
        if not raid:
            pending.clear()
            last = {}
            continue
        for tag, event in list(pending.items()):
            unit = units.get(tag)
            if not unit:
                del pending[tag]
                continue
            event["through"] = tick
            event["distance_moved"] = dist(event["start"], unit[3:5])
            event["range_after"] = dist(raid[3:5], unit[3:5])
            if unit[6] > last[tag][6] + 0.5:
                event["next_cooldown_rise"] = tick
                del pending[tag]
        for cmd in frame["commands"]:
            if cmd["code"] != 1 or cmd["ability"] != 16 or not cmd.get("point"):
                continue
            for tag in sorted(units.keys() & set(cmd["tags"])):
                unit = units[tag]
                if unit[6] <= 0:
                    continue
                event = {
                    "tick": tick,
                    "tag": tag,
                    "vitals": unit[5],
                    "cooldown": unit[6],
                    "start": unit[3:5],
                    "requested": dist(unit[3:5], cmd["point"]),
                    "range_before": dist(raid[3:5], unit[3:5]),
                    "through": tick,
                    "distance_moved": None,
                    "range_after": None,
                    "next_cooldown_rise": None,
                }
                pending[tag] = event
                events.append(event)
        last = units
    return events


def support_groups(samples, case):
    """Identify new units after the debug spawn and retain their original tags."""
    expected = Counter()
    for kind, count, _, _ in CASES[case][1:]:
        expected[kind] += count
    previous = {u[0] for u in samples[100 // 4]["units"]}
    groups = {kind: set() for kind in expected}
    for tag, enemy, kind, *_ in samples[104 // 4]["units"]:
        if not enemy and kind in groups and tag not in previous:
            groups[kind].add(tag)
    present = {u[0] for u in samples[CONTACT // 4]["units"] if not u[1]}
    tags = set().union(*groups.values())
    if len(tags) != expected.total() or any(
        len(ids) != expected[kind] or not ids <= present for kind, ids in groups.items()
    ):
        raise ValueError("support group missing or ambiguous before contact")
    return groups


def support_outcome(samples, tags, home, away):
    """Follow only the original support tags, even after reinforcements arrive."""
    home_orders = []
    sent_home = set()
    across = {}
    first_fire = None
    for frame in samples:
        tick = frame["tick"]
        for cmd in frame["commands"]:
            selected = tags.intersection(cmd["tags"])
            if (
                tick >= CONTACT
                and selected
                and cmd["code"] == 1
                and cmd["ability"] in (23, 3674)
                and cmd.get("point")
                and dist(cmd["point"], home) <= 14.5
            ):
                home_orders.append([tick, len(selected)])
                sent_home.update(selected)
        for tag, enemy, _, x, y, _, cooldown, _ in frame["units"]:
            if enemy or tag not in tags:
                continue
            if dist((x, y), away) < dist((x, y), home):
                across.setdefault(tag, tick)
            if (
                first_fire is None
                and tick >= CONTACT
                and cooldown > 0
                and dist((x, y), home) <= 14.5
            ):
                first_fire = tick
    return {
        "home_attack_orders": home_orders,
        "sent_home": len(sent_home),
        "first_home_cooldown": first_fire,
        "crossed_midfield": len(across),
        "first_crossing": min(across.values(), default=None),
        "crossed_without_home_order": len(across.keys() - sent_home),
    }


def worker_recovery(samples, miners, home):
    """Follow starting miners after an accepted Move. A point order has no unit tag."""
    records = {}
    for frame in samples:
        tick = frame["tick"]
        for cmd in frame["commands"]:
            if cmd["code"] != 1 or cmd["ability"] != 16:
                continue
            for tag in miners.intersection(cmd["tags"]):
                records.setdefault(tag, {"first_move": tick})["last_move"] = tick
        for unit in frame["units"]:
            tag = unit[0]
            if unit[1] or tag not in records:
                continue
            row = records[tag]
            point = unit[3:5]
            if unit[7]:
                row["stationary_since"] = None
            elif (
                row.get("point") != point
                or row.get("last_seen") != tick - 4
                or row.get("stationary_since") is None
                or tick == row["last_move"]
            ):
                row["stationary_since"] = tick
            row.update(last_seen=tick, point=point)

    result = []
    for tag, row in sorted(records.items()):
        if row.get("last_seen") != samples[-1]["tick"]:
            continue
        start = row.pop("stationary_since")
        result.append(
            {
                **row,
                "tag": tag,
                "distance_home": dist(home, row["point"]),
                "stationary_untargeted_loops": row["last_seen"] - start
                if start is not None
                else 0,
            }
        )
    return result


def review(path, case, flank, rush, focus=False):
    match = json.loads(path.read_bytes())
    host, guest = match["host"], match["guest"]
    raid = path.with_suffix(".raid")
    spec = scenario(case, flank, focus)
    if (
        json.loads(raid.read_bytes()) != spec
        or not sha256(raid) == host["raid_sha256"] == guest["raid_sha256"]
        or host["map"] != MAP
        or host["map_sha256"] != guest["map_sha256"]
        or host["opponent_binary_sha256"] != guest["binary_sha256"]
        or guest["opponent_binary_sha256"] != host["binary_sha256"]
        or host["race"] != CASES[case][0]
        or guest["race"] != "Protoss"
        or host.get("rush_goal", False) is not rush
        or host["player_id"] + guest["player_id"] != 3
        or not host["seed"] == guest["seed"] == 6791
        or guest["result"] != "Limit"
        or not guest["end_tick"] == host["loop_limit"] == LIMIT
        or host["stats"]["delayed_errors"]
        or host["stats"]["rejected"]
    ):
        raise ValueError("unexpected raid conditions or failed commands")
    validate_front_evidence(guest["raid"], spec["front"], advance=True, focus=focus)
    samples = frames(host)
    game = replay(host)
    tag, tick = next(iter(guest["raid"]["beam_confirmed"].items()))
    if not CONTACT + 8 <= tick < LIMIT or not any(
        unit[0] == int(tag) and unit[1] and unit[2] == 495
        for sample in samples[tick // 4 :]
        for unit in sample["units"]
    ):
        raise ValueError("expected a visible Oracle after beam activation")
    workers = {45, 84, 104}
    for at, _, victim in guest["raid"].get("worker_targets", []):
        if at >= LIMIT or not any(
            u[0] == victim and not u[1] and u[2] in workers
            for u in samples[at // 4]["units"]
        ):
            raise ValueError("attack did not target an observed host worker")
    miners = {
        u[0]
        for u in samples[CONTACT // 4]["units"]
        if not u[1] and u[2] in workers and u[7]
    }
    base = host["checkpoints"][0]["bases"][0]
    if not miners or base["patches"] != 8 or not base["assigned"]:
        raise ValueError("expected a working mineral line before the attack")
    moves = [
        s["tick"]
        for s in samples[CONTACT // 4 :]
        for c in s["commands"]
        if c["code"] == 1 and c["ability"] == 16 and miners.intersection(c["tags"])
    ]
    side = host["player_id"]
    losses = score(game["kills"], side)
    groups = support_groups(samples, case)
    support = set().union(*groups.values())
    kill = next((k for k in game["kills"] if k[1] != side and k[2] == "Oracle"), None)
    away = game["bases"][str(3 - side)][1:3]
    diff = (host.get("shadow") or {}).get("first_difference")
    return {
        "case": case,
        "flank": flank,
        "rush": rush,
        "binary": host["binary_sha256"],
        "guest": guest["binary_sha256"],
        "lobby_seed": lobby_seed(host["replay_path"]),
        "beam_confirmed": tick,
        "visible_beam": beam_state(samples, int(tag)),
        "worker_targets": guest["raid"].get("worker_targets", []),
        "first_seen": next(
            s["tick"]
            for s in samples[1:]
            if any(u[0] == int(tag) and u[1] and u[2] == 495 for u in s["units"])
        ),
        "oracle_lost_at": kill and kill[0],
        "oracle_killer": kill and kill[5],
        "by_kind": {
            kind: {
                "tags": sorted(ids),
                **support_outcome(samples[1:], ids, spec["home"], away),
            }
            for kind, ids in groups.items()
        },
        "reload_steps": reload_steps(samples[CONTACT // 4 :], support, int(tag)),
        "support": support_outcome(samples[1:], support, spec["home"], away),
        "first_change": diff and diff["tick"],
        "first_move": min(moves, default=None),
        "move_commands": len(moves),
        "worker_recovery": worker_recovery(
            samples[CONTACT // 4 :], miners, spec["home"]
        ),
        "losses": dict(losses["losses"]),
        "workers_lost": losses["worker_losses"],
        "minerals_collected": host["score"]["collected_minerals"],
        "charged_events": host["stats"]["charged_events"],
        "assigned_by_loop": {
            s["tick"]: s["bases"][0]["assigned"] for s in host["checkpoints"]
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("arena", "binary", "guest", "output"):
        parser.add_argument(key, type=Path)
    parser.add_argument("case", choices=CASES)
    parser.add_argument(
        "--workers",
        action="store_true",
        help="Have the Oracle target visible workers after its initial approach",
    )
    parser.add_argument("--rush", action="store_true")
    parser.add_argument("--flank", action="store_true")
    parser.add_argument("--shadow", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    path = args.output / "match.json"
    raid = path.with_suffix(".raid")
    raid.write_text(json.dumps(scenario(args.case, args.flank, args.workers)))
    match = run_duel(
        args.binary,
        resolve_map(args.arena, MAP),
        host_race=CASES[args.case][0],
        guest_race="Protoss",
        guest_binary=args.guest,
        seed=6791,
        gas=True,
        expand=True,
        host_rush_goal=args.rush,
        loop_limit=LIMIT,
        study_from=4,
        raid=raid,
        shadow=args.shadow,
        replay=path.with_suffix(".SC2Replay"),
    )
    path.write_text(json.dumps(match))
    print(
        json.dumps(
            review(path, args.case, args.flank, args.rush, args.workers), indent=2
        )
    )


if __name__ == "__main__":
    main()
