"""Compare budgeted Rust controllers on a captured formation in restarted SC2 games.

Reuse the starting unit types and positions. Health, upgrades, orders and
facing come from the new game. Each trial starts a fresh fight.
"""

import argparse
import hashlib
import json
import math
import tempfile
from collections import Counter
from pathlib import Path

from branch_drill import MAP, STEP, death_events, state
from drill_comparison import unit as normalize_unit
from drill_orders import observation
from first_attack import capture, visible_opponents
from guard_focus import load_capture
from native_opening import sha256
from observe_workers import BUILD, client
from play_review import save
from recipient_weapons import catalogue
from recipient_weapons import features as weapon_features
from volley_choice import measure
from volley_controller import ScheduledGuards
from worker_choice import observe, send, start

END = 240


def formation(path, *, enemy_race="Zerg"):
    from s2clientprotocol import sc2api_pb2 as sc

    wire, frames, _ = load_capture(path, STEP)
    info = sc.Response.FromString((wire / "info.pb").read_bytes()).game_info
    (row,) = json.loads(path.read_bytes())["scenarios"]
    if info.local_map_path != MAP or (
        enemy_race and row["enemy_race"] != enemy_race
    ):
        raise ValueError("expected the selected enemy race on the restart map")
    tick = min(frames)
    obs = observation({"path": wire, "side": 1}, tick).observation
    enemies = [u for u in obs.raw_data.units if u.alliance == 4 and u.display_type == 1]
    catalog = sc.Response.FromString((wire / "data.pb").read_bytes()).data
    names = {u.unit_id: normalize_unit(u.name) for u in catalog.units}
    expected = Counter()
    for name, n in row["p2_start_types"].items():
        expected[normalize_unit(name)] += n
    if (
        len(enemies) != row["p2_start_cnt"]
        or Counter(names[u.unit_type] for u in enemies) != expected
    ):
        raise ValueError("need the full opposing formation in sight")
    units = sorted([*frames[tick].values(), *enemies], key=lambda u: u.tag)
    if any(u.passengers or u.owner not in (1, 2) for u in units):
        raise ValueError("expected unloaded two-player forces")
    return row, [(u.owner, u.unit_type, u.pos.x, u.pos.y) for u in units]


def roster(obs, units):
    expected = Counter((owner, kind) for owner, kind, _, _ in units)
    present = [
        u
        for u in obs.raw_data.units
        if u.display_type == 1 and (u.owner, u.unit_type) in expected
    ]
    if Counter((u.owner, u.unit_type) for u in present) != expected:
        raise ValueError("missing, hidden or ambiguous starting units")
    return [sorted(u.tag for u in present if u.owner == side) for side in (1, 2)]


def trial(rpc, args, units, guard, restart):
    from s2clientprotocol import common_pb2 as c
    from s2clientprotocol import debug_pb2 as d
    from s2clientprotocol import sc2api_pb2 as sc

    start(rpc, args, restart)
    observe(rpc, STEP)
    dx, dy = args.offset
    wave = []
    for owner, kind, x, y in units:
        if owner == 2:
            x += dx
            y += dy
        spawn = d.DebugCreateUnit(
            unit_type=kind, quantity=1, owner=owner, pos=c.Point2D(x=x, y=y)
        )
        wave.append(d.DebugCommand(create_unit=spawn))
    rpc(debug=sc.RequestDebug(debug=wave))
    obs = observe(rpc, 2 * STEP)
    ours, theirs = roster(obs, units)
    tags = set(ours + theirs)
    prefix = hashlib.sha256(repr(state(obs)).encode()).hexdigest()
    deaths, frames, checks = {}, {}, {}
    start_tick = obs.game_loop
    warmup = getattr(args, "warmup", 0)
    previous, weapon_state = None, None
    for n in range(0, END + STEP, STEP):
        if n:
            previous, obs = obs, observe(rpc, n + 2 * STEP)
        frames[n] = capture(obs, tags)
        for tag in tags.intersection(death_events(obs)):
            deaths.setdefault(tag, n)
        if n in (32, 80, 160, END):
            checks[n] = measure(frames, deaths, ours, theirs, None)
            if checks[n]["taken"] is None:
                raise ValueError("friendly disappeared without a death event")
        live = [t for t in ours if t in frames[n] and t not in deaths]
        if not live or n == END:
            continue
        guard.skip_duplicates = n >= warmup and guard.omit_at in ("all", obs.game_loop)
        commands = guard(rpc, obs, live)
        if guard.capture_weapons and weapon_state is None and n >= warmup:
            omitted = repeated_recipients(commands, frames[n])
            if omitted:
                static = rpc(
                    data=sc.RequestData(unit_type_id=True, effect_id=True)
                ).data
                weapon_state = weapon_features(
                    obs, catalogue(static), omitted, previous=previous
                )
        foe = visible_opponents(obs, frames[n], theirs)
        if foe and any(u.tag in live and not u.is_flying for u in obs.raw_data.units):
            send(rpc, [(foe, 23, tuple(args.press))])
    result = {
        "prefix": prefix,
        "start_tick": start_tick,
        "warmup": warmup,
        "checks": checks,
        "commands": guard.log,
        "deaths": deaths,
        "frames": frames,
        "ours": ours,
        "theirs": theirs,
    }
    if weapon_state is not None:
        result["weapon_state"] = weapon_state
    return result


def repeated_recipients(commands, frame):
    repeated = {}
    for c in commands:
        if c["ability"] not in (23, 3674) or not c["target"] or c["queued"]:
            continue
        matched = [tag for tag in c["units"] if frame[tag][4] == c["target"]]
        if 0 < len(matched) < len(c["units"]):
            repeated.update((tag, c["target"]) for tag in matched)
    return repeated


def first_repeat(control):
    """Use the accepted baseline inputs and the pre-command observation only."""
    for tick, commands in control["commands"]:
        if tick - control["start_tick"] < control.get("warmup", 0):
            continue
        if repeated_recipients(
            commands, control["frames"][tick - control["start_tick"]]
        ):
            return tick
    return None


def run(rpc, args, units, folder):
    hold_only = getattr(args, "hold_only", False)
    policies = {"hold": args.before}
    recipients = getattr(args, "recipients", False)
    if recipients:
        policies.update(first=args.before, all=args.before)
    elif not hold_only:
        policies["intercept"] = args.before
    if args.after:
        policies["candidate"] = args.after
    trials = {}
    for arm in (*policies, *reversed(policies)):
        guard = ScheduledGuards(policies[arm].resolve(), folder, args.caps)
        guard.capture_weapons = recipients and arm == "hold"
        guard.intercept_banelings = arm == "intercept" or (
            arm == "candidate" and not hold_only
        )
        guard.omit_at = (
            first_repeat(trials["hold"])
            if arm == "first"
            else ("all" if arm == "all" else None)
        )
        try:
            result = trial(rpc, args, units, guard, bool(trials))
        finally:
            guard.close()
        if trials.setdefault(arm, result) != result:
            raise ValueError(f"{arm} failed to reproduce")
        if trials["hold"]["prefix"] != result["prefix"]:
            raise ValueError("different initial observations")
    return trials


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("home", "arena", "before", "output"):
        p.add_argument(name, type=Path)
    p.add_argument("--after", type=Path)
    p.add_argument(
        "--warmup",
        type=int,
        default=0,
        help="keep Hold for this many loops before testing recipient changes",
    )
    p.add_argument(
        "--seed", type=int, help="override the captured seed for all restarts"
    )
    p.add_argument(
        "--recipients",
        action="store_true",
        help="omit active attackers on the first overlapping step or throughout the fight",
    )
    p.add_argument(
        "--hold-only",
        action="store_true",
        help="compare default scheduling without experimental interception",
    )
    p.add_argument("--caps", nargs=3, type=float, required=True)
    p.add_argument("--offset", nargs=2, type=float, default=(0, 0))
    p.add_argument("--press", nargs=2, type=float, required=True)
    args = p.parse_args()
    if (
        not all(math.isfinite(x) for x in (*args.caps, *args.press, *args.offset))
        or min(args.caps) <= 0
    ):
        p.error("need finite geometry and positive command limits")
    if args.warmup and (
        not args.recipients or not 0 < args.warmup < END or args.warmup % STEP
    ):
        p.error("warmup requires a recipient test and a valid observation step")
    if args.recipients and (args.after or args.hold_only):
        p.error("--recipients uses a single dispatcher without other trial policies")
    if args.hold_only and not args.after:
        p.error("--hold-only requires --after")
    row, units = formation(args.arena)
    args.race, args.map = row["race"], MAP
    if args.seed is None:
        args.seed = row["duel_seed"]
    if not 0 < args.seed < 2**32:
        p.error("expected a positive 32-bit seed")
    files = [args.arena, args.before, args.home / "Maps" / MAP]
    if args.after:
        files.append(args.after)
    hashes = [sha256(f) for f in files]
    with (
        tempfile.TemporaryDirectory(dir=args.output.parent) as tmp,
        client(args.home.resolve(), tmp) as rpc,
    ):
        trials = run(rpc, args, units, Path(tmp))
    if hashes != [sha256(f) for f in files]:
        raise ValueError("inputs changed while testing")
    save(
        args.output,
        json.dumps(
            {
                "build": BUILD,
                "scenario": row["id"],
                "hold_only": args.hold_only,
                "recipients": args.recipients,
                "seed": args.seed,
                "units": units,
                "arena_sha256": hashes[0],
                "before_sha256": hashes[1],
                "map_sha256": hashes[2],
                "after_sha256": hashes[3] if args.after else None,
                "offset": args.offset,
                "caps": args.caps,
                "press": args.press,
                "trials": trials,
            }
        ),
    )
