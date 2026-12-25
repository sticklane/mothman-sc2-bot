"""Run a scripted Defender Zone during a native Terran attack, optionally with a home raid."""

import argparse
import json
import math
from pathlib import Path

from assault_study import frames, replay, score
from native_duel import run_duel
from native_opening import sha256

# Acropolis starts. The first case uses the recorded deployment point.
# SC2 may path around that location, so also test the actual approach.
CASES = {
    # Tanks, aircraft, target
    "first": ([104, 40], [114, 45], [113.34, 40.73]),
    "path": ([104, 40], [118, 61], [115, 58]),
    "inner": ([104, 40], [121, 60], [118, 57]),
    "outer": ([104, 40], [117, 63], [114, 60]),
    "center": ([104, 40], [108, 51], [105, 48]),
    "close": ([136, 64], [141, 54], [138, 51]),
    "moving": ([136, 64], [141, 54], [138, 51]),
    # Threaten the starting mineral line during the same distant Tank push.
    "minerals": ([104, 40], [33, 145], [30, 142]),
    "minerals-reinforced": ([104, 40], [33, 145], [30, 142]),
    "minerals-north": ([104, 40], [36, 146], [33, 143]),
    "minerals-west": ([104, 40], [31, 141], [28, 138]),
    "reverse": ([40, 108], [35, 124], [38, 121]),
}


def scenario(case, raid=False, release=464, *, sentries=3, orbital=False):
    if type(sentries) is not int or not 0 <= sentries <= 3 or type(orbital) is not bool:
        raise ValueError(
            "expected zero to three defenders and a boolean Orbital option"
        )
    if type(release) is not int or release < 104 or release % 4:
        raise ValueError(
            "release needs at least 64 loops from deployment and a four-loop boundary"
        )
    tanks, aircraft, target = CASES[case]
    reverse = case == "reverse"
    offset = -4 if reverse else 4
    waves = []
    if case == "moving":
        waves.append(
            {"tick": 40, "dx": 103, "dy": -84, "count": 2, "kind": 49, "ally": False}
        )
    if case == "minerals-reinforced":
        # Intercept the Tank approach while the Liberator still covers the workers.
        waves.append(
            {"tick": 360, "dx": 103, "dy": -84, "count": 2, "kind": 49, "ally": False}
        )
    if raid:
        waves.append(
            {
                "tick": 156,
                "dx": offset,
                "dy": offset,
                "count": 2,
                "kind": 49,
                "ally": False,
            }
        )
    return {
        "home": [142.5, 33.5] if reverse else [33.5, 138.5],
        "natural": [142.5, 59] if reverse else [33.5, 113.5],
        "waves": waves,
        "focus": False,
        "zone": {
            "tick": 40,
            "release": release,
            "aircraft": aircraft,
            "target": target,
            "tanks": tanks,
            "sentries": sentries,
            "orbital": orbital,
        },
    }


def tank_metrics(samples, zone):
    start = zone["tick"] + 4
    release = zone["release"]
    tags = set()
    active = []
    stopped = set()
    resumed = set()
    orders = []
    health = {}
    for frame in samples:
        tick = frame["tick"]
        if tick < start:
            continue
        tanks = {u[0]: u for u in frame["units"] if not u[1] and u[2] in (32, 33)}
        if tick == start:
            if len(tanks) != 3 or any(
                math.dist(u[3:5], zone["tanks"]) > 4 for u in tanks.values()
            ):
                raise ValueError("missing or misplaced starting Tanks")
            tags = set(tanks)
        if tick in (release, samples[-1]["tick"]):
            health[tick] = sum(u[5] for tag, u in tanks.items() if tag in tags)
        for kind, alliance, x, y, radius in frame.get("zones", []):
            if (
                kind == 9
                and alliance == 4
                and radius > 0
                and math.dist((x, y), zone["target"]) < 0.01
            ):
                active.append(tick)
        for c in frame["commands"]:
            selected = tags.intersection(c["tags"])
            if not selected or c["code"] != 1:
                continue
            orders.append([tick, c["ability"], sorted(selected)])
            if c["ability"] == 4:
                stopped.update(selected)
            if tick > release and c["ability"] == 23 and c.get("point"):
                resumed.update(stopped.intersection(selected))
    if not tags or not active or active[0] >= release or release not in health:
        raise ValueError("no confirmed active enemy zone before release")
    return {
        "visible_active_loops": [active[0], active[-1]],
        "hp_at_release": health[release],
        "final_hp": health[samples[-1]["tick"]],
        "stopped": len(stopped),
        "resumed_after_release": len(resumed),
        "tank_orders": orders,
    }


def sighting_metrics(samples):
    """Raw contacts, tile vision and accepted point scans are separate events."""
    first_contact = first_sight = None
    scans = []
    for frame in samples:
        cells = dict(frame.get("enemy_cells", []))
        guns = [u for u in frame.get("units", []) if u[1] and u[2] == 32]
        if guns and first_contact is None:
            first_contact = frame["tick"]
        if first_sight is None and any(cells.get(u[0]) == 2 for u in guns):
            first_sight = frame["tick"]
        for c in frame["commands"]:
            if c["ability"] == 399 and c["code"] == 1:
                scans.append(frame["tick"])
    return {
        "first_artillery_contact": first_contact,
        "first_artillery_in_vision": first_sight,
        "accepted_scans": scans,
    }


def review(folder):
    duel = json.loads((folder / "trial.json").read_text())
    host = duel["host"]
    spec = json.loads((folder / "raid.json").read_text())
    zone = spec["zone"]
    if (
        sha256(folder / "raid.json") != host["raid_sha256"]
        or duel["guest"]["raid_sha256"] != host["raid_sha256"]
        or duel["guest"]["raid"].get("zone_orders")
        != [zone["tick"] + 4, zone["release"]]
        or host["opponent_binary_sha256"] != duel["guest"]["binary_sha256"]
        or host["race"] != "Terran"
        or host["opponent"] != "Terran"
        or host.get("wait_for_support") is not True
        or not isinstance(host.get("support_tech"), dict)
    ):
        raise ValueError("unexpected drill setup")
    game = replay(host)
    side = host["player_id"]
    if math.dist(game["bases"][str(side)][1:], spec["home"]) > 1:
        raise ValueError("wrong replay start")
    trace = frames(host)
    losses = [r for r in game["kills"] if r[1] == side]
    if duel["guest"]["raid"]["sentries"] != zone.get("sentries", 3):
        raise ValueError("defender count differs from scenario")
    starting_orbitals = sum(
        not u[1] and u[2] == 132
        for frame in trace
        if frame["tick"] == zone["tick"] + 4
        for u in frame["units"]
    )
    if starting_orbitals != int(zone.get("orbital", False)):
        raise ValueError("unexpected starting Orbital Command count")
    result = tank_metrics(trace, zone)
    result.update(sighting_metrics(trace))
    result["enemy_tank_losses"] = sum(
        r[1] == 3 - side and r[2] in ("SiegeTank", "SiegeTankSieged")
        for r in game["kills"]
    )
    result["min_observed_enemy_cc_hp"] = min(
        (u[5] for f in trace for u in f.get("units", []) if u[1] and u[2] == 18),
        default=None,
    )
    end = host["checkpoints"][-1]
    if end["tick"] != host["end_tick"]:
        raise ValueError("missing final economy checkpoint")
    result.update(
        surviving_workers=end["workers"],
        assigned_at_halls=sum(base["assigned"] for base in end["bases"]),
        liberator_kills=sum(
            r[2] in ("SiegeTank", "SiegeTankSieged")
            and r[5] in ("LiberatorAG", "Liberator")
            for r in losses
        ),
        tank_losses=sum(r[2] in ("SiegeTank", "SiegeTankSieged") for r in losses),
        workers_lost=score(losses, side)["worker_losses"],
        minerals=host["score"]["collected_minerals"],
        replay_sha256=host["replay_sha256"],
        binary_sha256=host["binary_sha256"],
    )
    return host, result


def compare(before, after):
    (a, control), (b, trial) = map(review, (before, after))
    if any(
        a[k] != b[k]
        for k in (
            "raid_sha256",
            "opponent_binary_sha256",
            "map_sha256",
            "seed",
            "loop_limit",
            "caps",
            "player_id",
        )
    ):
        raise ValueError("different guest, scenario or settings")
    # Multiplayer collision resolution can diverge despite matching seeds.
    # Report the earliest state drift even if the orders still match.
    drift = change = None
    for x, y in zip(frames(a), frames(b), strict=True):
        if drift is None and (
            x["digest"] != y["digest"] or x.get("units") != y.get("units")
        ):
            drift = x["tick"]
        if [c for c in x["commands"] if c["tags"]] != [
            c for c in y["commands"] if c["tags"]
        ]:
            change = x["tick"]
            break
    return {
        "state_drift_through_change": drift,
        "first_changed_unit_command": change,
        "before": control,
        "after": trial,
    }


def run(args):
    spec = scenario(
        args.case, args.raid, args.release, sentries=args.sentries, orbital=args.orbital
    )
    if args.limit <= args.release or args.limit % 4:
        raise ValueError("limit must be a four-loop boundary after release")
    root = args.output.resolve()
    if not root.is_relative_to(args.arena.resolve()):
        raise ValueError("keep the drill under the local arena")
    root.mkdir(parents=True)
    for name, binary in (("before", args.before), ("after", args.after)):
        d = root / name
        d.mkdir()
        path = d / "raid.json"
        path.write_text(json.dumps(spec))
        duel = run_duel(
            binary,
            args.arena / "maps/AcropolisAIE.SC2Map",
            host_race="Terran",
            guest_race="Terran",
            seed=6792,
            loop_limit=args.limit,
            gas=True,
            expand=True,
            study_from=4,
            guest_binary=args.raider,
            replay=d / "game.SC2Replay",
            raid=path,
        )
        (d / "trial.json").write_text(json.dumps(duel))
    result = compare(root / "before", root / "after")
    (root / "comparison.json").write_text(json.dumps(result, indent=2))
    return root / "comparison.json"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("case", choices=CASES)
    for arg in ("before", "after", "raider", "output"):
        parser.add_argument(arg, type=Path)
    parser.add_argument("--sentries", type=int, choices=range(4), default=3)
    parser.add_argument(
        "--orbital",
        action="store_true",
        help="Give both hosts an Orbital Command to isolate vision decisions",
    )
    parser.add_argument("--limit", type=int, default=704)
    parser.add_argument("--raid", action="store_true")
    parser.add_argument("--release", type=int, default=464)
    parser.add_argument("--arena", type=Path, default=Path.home() / "sc2-local-arena")
    print(run(parser.parse_args()))
