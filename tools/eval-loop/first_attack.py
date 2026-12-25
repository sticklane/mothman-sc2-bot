"""Test a frozen pro target ranking as the opening order in local SC2 fights."""

import argparse
import hashlib
import json
import math
import tempfile
from pathlib import Path

from branch_drill import MAP, STEP, death_events, state, visible
from motion_opening import ARRIVAL, anchors, forecast
from native_opening import sha256
from observe_workers import BUILD, client
from play_review import save
from target_advisor import predict, recommend
from target_context import catalog, example, reach
from volley_choice import frame, measure
from volley_controller import Guards, ScheduledGuards
from worker_choice import observe, send, start, xy

# Actor, group size, opposing front and rear lines.
FORCES = {
    "ZvZ": (110, 5, (110, 3), (107, 2)),
    "TvZ": (48, 8, (105, 6), (9, 2)),
    "PvZ": (74, 5, (110, 3), (107, 2)),
}
POINT = (87, 90)
BACK = (65, 90)
ARMS = ("point", "support", "rank")
RESET = 32
HORIZON = 160


def setup(rpc, matchup, depth, shift, names, weapons, rear_count):
    observe(rpc, STEP)
    actor, n, front, back = FORCES[matchup]
    if rear_count is not None:
        back = (back[0], rear_count)
    x = 76 + reach(weapons, names[actor], names[front[0]]) + 1.75
    lines = [(1, actor, n, 76, 0), (2, *front, x, 0), (2, *back, x + depth, shift)]
    obs = spawn(rpc, lines)
    groups = []
    for owner, kind, count, _, _ in lines:
        units = sorted(visible(obs, owner, kind), key=lambda u: u.tag)
        if len(units) != count or any(
            u.health < u.health_max or u.weapon_cooldown for u in units
        ):
            raise ValueError(
                f"expected {count} fresh visible {names[kind]}, got {len(units)}"
            )
        groups.append(units)
    return obs, groups


def spawn(rpc, lines, *, center_y=90):
    from s2clientprotocol import common_pb2 as c
    from s2clientprotocol import debug_pb2 as d
    from s2clientprotocol import sc2api_pb2 as sc

    wave = []
    for owner, kind, count, column, offset in lines:
        for i in range(count):
            y = center_y + offset + (i - (count - 1) / 2) * 1.3
            wave.append(
                d.DebugCommand(
                    create_unit=d.DebugCreateUnit(
                        unit_type=kind,
                        owner=owner,
                        pos=c.Point2D(x=column, y=y),
                        quantity=1,
                    )
                )
            )
    rpc(debug=sc.RequestDebug(debug=wave))
    obs = observe(rpc, STEP * 2)
    return obs


def decide(matchup, groups, names, weapons, model):
    us, front, back = groups
    enemies = front + back

    def pos(u):
        return names[u.unit_type], *xy(u)

    row = example(
        matchup, list(map(pos, us)), map(pos, enemies), weapons, "unknown", None
    )
    if not row or len(row["options"]) != 2:
        raise ValueError("expected two alternative types")
    row["prior_target"] = None
    row["history"] = predict(model, [row])[0]
    supported = min(row["options"], key=lambda o: (-o[2], o[1], o[0]))[0]
    ranked = recommend(row, "history")

    def target(kind):
        def score(v):
            distances = [math.dist(xy(u), xy(v)) for u in us]
            limit = reach(weapons, names[us[0].unit_type], kind) + 1
            return -sum(d <= limit for d in distances), min(distances), v.tag

        return min((u for u in enemies if names[u.unit_type] == kind), key=score).tag

    return row, {"point": POINT, "support": target(supported), "rank": target(ranked)}


def capture(obs, roster):
    result = frame(obs, roster)
    for u in obs.raw_data.units:
        if u.tag in result:
            result[u.tag][0] += u.shield
    return result


def visible_opponents(obs, positions, tags):
    # After the last nearby scout dies, display_type can still report a unit
    # on a fogged tile for one frame. SC2 rejects scripted orders to that tag.
    grid = obs.raw_data.map_state.visibility
    if grid.bits_per_pixel != 8 or len(grid.data) != grid.size.x * grid.size.y:
        raise ValueError("expected SC2 visibility bytes")
    live = []
    for tag in tags:
        if tag in positions:
            x, y = map(int, positions[tag][2:4])
            if grid.data[y * grid.size.x + x] == 2:
                live.append(tag)
    return live


def withdrawing(before, after, group, target, limit):
    """Use only observed displacement. Preserve an available shot."""
    if target not in after:
        return False
    pos = after[target][2:4]
    old = before[target][2:4]
    live = [k for k in group if k in after]
    return bool(live) and all(
        math.dist(after[k][2:4], pos) > limit
        and math.dist(before[k][2:4], pos) > math.dist(before[k][2:4], old)
        for k in live
    )


def assignments(groups, target):
    """Keep the predicted type, allowing each shooter to pick its nearest unit."""
    enemies = groups[1] + groups[2]
    kind = next(u.unit_type for u in enemies if u.tag == target)
    orders = {}
    for u in groups[0]:
        nearest = min(
            (v for v in enemies if v.unit_type == kind),
            key=lambda v: (math.dist(xy(u), xy(v)), v.tag),
        )
        orders.setdefault(nearest.tag, []).append(u.tag)
    return [(tags, 23, tag) for tag, tags in sorted(orders.items())]


CONDITIONAL = ("adaptive", "confirmed", "local")
HANDOFF = {"native": 0, "brief": STEP, "rank": RESET, "split": RESET, "point": RESET}


def still_attacking(before, after, orders, limits, confirm=None):
    """Release a group on loss of contact or withdrawal beyond reach."""
    kept = []
    for tags, ability, target in orders:
        if target not in after or not any(tag in after for tag in tags):
            continue
        away = withdrawing(before, after, tags, target, limits[target])
        if confirm is not None:
            if not away:
                confirm.discard(target)
            elif target not in confirm:
                confirm.add(target)
                away = False
        if not away:
            kept.append((tags, ability, target))
    return kept


def checkpoints(motion, follow):
    result = {STEP, RESET, 80, HORIZON}
    if motion or follow:
        result.add(ARRIVAL)
        if follow:
            result.add(2 * ARRIVAL)
    return result


def trial(rpc, args, arm, restart, names, weapons, model, guard=None):
    start(rpc, args, restart)
    obs, groups = setup(
        rpc, args.matchup, args.depth, args.shift, names, weapons, args.rear_count
    )
    row, choices = decide(args.matchup, groups, names, weapons, model)
    lane = getattr(args, "motion", None)
    checks_at = checkpoints(lane, getattr(args, "follow", False))
    if lane:
        row["motion"] = forecast(
            args.lane_model,
            args.matchup,
            anchors(rpc, obs, args.race),
            [(u.tag, names[u.unit_type], xy(u)) for u in groups[0]],
            [(names[u.unit_type], xy(u)) for group in groups[1:] for u in group],
        )
    horizon = max(checks_at)
    prefix = hashlib.sha256(repr(state(obs)).encode()).hexdigest()
    us, front, back = [[u.tag for u in group] for group in groups]
    enemies = front + back
    roster = set(us + enemies)
    frames = {0: capture(obs, roster)}
    deaths = {}
    checks = {}
    issued = choices["support"] if arm == "local" else choices.get(arm, choices["rank"])
    if arm in ("native", "intercept"):
        initial = []
        guard(rpc, obs, us)
    elif arm in ("forward", "back"):
        initial = [(us, 16, POINT if arm == "forward" else BACK)]
    elif arm in ("split", "brief", *CONDITIONAL):
        initial = assignments(groups, issued)
    else:
        initial = [(us, 23, issued)]
    release = None
    pending = initial if arm in CONDITIONAL else []
    confirm = set() if arm in ("local", "confirmed") else None
    limits = {
        u.tag: reach(weapons, row["actor"], names[u.unit_type]) + 1
        for u in groups[1] + groups[2]
    }
    released = {}
    send(
        rpc,
        [
            *initial,
            (front, 23, (72, 90)),
            (back, 16, (87, 90))
            if args.retreat or args.feint
            else (back, 23, (72, 90)),
        ],
    )
    for t in range(STEP, horizon + STEP, STEP):
        obs = observe(rpc, 2 * STEP + t)
        frames[t] = capture(obs, roster)
        for tag in roster.intersection(death_events(obs)):
            deaths.setdefault(tag, t)
        if t in checks_at:
            checks[t] = measure(frames, deaths, us, enemies, choices["rank"])
        # The final sighting can still include enemies on the frame where
        # the last defender dies. SC2 then rejects further opponent orders.
        # Keep sampling the full horizon and preserve all confirmed losses.
        if all(k in deaths for k in us):
            continue
        if t == STEP and arm == "watch":
            target = next(u for u in groups[1] + groups[2] if u.tag == issued)
            limit = reach(weapons, row["actor"], names[target.unit_type]) + 1
            if withdrawing(frames[0], frames[t], us, issued, limit):
                live = [k for k in us if k in frames[t]]
                send(rpc, [(live, 23, POINT)])
                release = t
        if guard and HANDOFF.get(arm, STEP) <= t < horizon:
            pending = (
                still_attacking(frames[t - STEP], frames[t], pending, limits, confirm)
                if t < RESET
                else []
            )
            locked = {tag for tags, _, _ in pending for tag in tags}
            live = [k for k in us if k in frames[t] and k not in locked]
            for k in live:
                released.setdefault(k, t)
            if live:
                guard(rpc, obs, live)
        if args.feint and t == STEP:
            if not all(k in frames[t] for k in back):
                raise ValueError("lost sight of rear line before counterattack")
            send(rpc, [(back, 23, (72, 90))])
        if args.press and t < horizon:
            # The built-in AI can turn around after a successful input.
            # Keep the same attack order active on all observed opponents.
            group = front if t == STEP and args.feint else enemies
            live = visible_opponents(obs, frames[t], group)
            if live:
                send(rpc, [(live, 23, (72, 90))])
        if t == RESET:
            commands = []
            for group, dest in ((us, POINT), (enemies, (72, 90))):
                if (guard and group == us) or (
                    (args.feint or args.press) and group == enemies
                ):
                    continue
                live = (
                    [tag for tag in us if tag in frames[t]]
                    if group == us
                    else visible_opponents(obs, frames[t], group)
                )
                if live:
                    commands.append((live, 23, dest))
            send(rpc, commands)
    return {
        "prefix": prefix,
        "prediction": row,
        "choices": choices,
        "controller": guard.log if guard else None,
        "handoff": released if arm in CONDITIONAL else None,
        "initial": initial,
        "release": release,
        "groups": [us, front, back],
        "frames": frames,
        "deaths": deaths,
        "checks": checks,
    }


def run(rpc, args, names, weapons, model, folder):
    trials = {}
    arms = (*ARMS, "watch", "split") if args.variants else ARMS
    if getattr(args, "motion", None):
        arms = ("point", "rank", "forward", "back")
    if args.guards:
        arms = (
            ("native", "brief", "adaptive", "confirmed")
            if args.adaptive
            else tuple(HANDOFF)
        )
    if getattr(args, "dispatcher", None):
        arms = ("native",)
    if args.compare_types:
        arms = ("local", "confirmed")
    if args.intercept_banelings:
        arms = (
            ("native", "local", "confirmed", "intercept")
            if args.compare_types
            else ("native", "intercept")
        )
    for arm in (*arms, *reversed(arms)):
        if getattr(args, "dispatcher", None):
            guard = ScheduledGuards(args.dispatcher.resolve(), folder, args.caps)
        else:
            guard = (
                Guards(args.guards.resolve(), folder, False) if args.guards else None
            )
        if arm == "intercept":
            guard.intercept_banelings = True
        try:
            r = trial(rpc, args, arm, bool(trials), names, weapons, model, guard)
        finally:
            if guard:
                guard.close()
        if trials and any(
            r[k] != trials[arms[0]][k]
            for k in ("prefix", "prediction", "choices", "groups")
        ):
            raise ValueError("different observation or prediction at release")
        if trials.setdefault(arm, r) != r:
            raise ValueError(f"{arm} did not reproduce")
        print(arm, r["initial"], r["checks"][max(r["checks"])], flush=True)
    if args.variants:
        a, b = trials["rank"], trials["watch"]
        for t in a["frames"]:
            if (not b["release"] or t <= b["release"]) and a["frames"][t] != b[
                "frames"
            ][t]:
                raise ValueError("diverged before the pursuit decision")
    return trials


def main():
    import torch

    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("home", type=Path)
    p.add_argument("folder", type=Path)
    p.add_argument("data", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("--matchup", choices=FORCES, required=True)
    p.add_argument(
        "--rear-count",
        type=int,
        choices=range(1, 9),
        help="vary the number of rear attackers",
    )
    p.add_argument("--seed", type=int, default=6891)
    p.add_argument("--depth", type=float, choices=(1.5, 1.75, 2.0), default=1.5)
    p.add_argument(
        "--shift", type=float, choices=(-1.5, -0.75, 0, 0.75, 1.5), default=0
    )
    response = p.add_mutually_exclusive_group()
    response.add_argument(
        "--retreat",
        action="store_true",
        help="withdraw rear line, recall visible survivors at loop 32",
    )
    response.add_argument(
        "--feint",
        action="store_true",
        help="withdraw and counterattack after four loops under vision",
    )
    p.add_argument(
        "--press",
        action="store_true",
        help="repeat opposing attack every observation after the opening",
    )
    mode = p.add_mutually_exclusive_group()
    mode.add_argument(
        "--dispatcher",
        type=Path,
        help="run Rust with scheduling and real receipts, optionally adding --intercept-banelings",
    )
    p.add_argument("--caps", type=float, nargs=3, metavar=("APM", "EPM", "BURST"))
    mode.add_argument("--guards", type=Path, help="measure transfer to Rust Hold micro")
    mode.add_argument(
        "--variants",
        action="store_true",
        help="test breaking pursuit and dividing fire",
    )
    p.add_argument(
        "--adaptive",
        action="store_true",
        help="return individual groups to Rust as targets leave",
    )
    p.add_argument(
        "--compare-types",
        action="store_true",
        help="hold the confirmed handoff and assignment rule fixed while varying the chosen type",
    )
    p.add_argument(
        "--intercept-banelings",
        action="store_true",
        help="compare Rust controllers from release, adding both scripted openings with --compare-types",
    )
    mode.add_argument(
        "--motion",
        type=Path,
        help="test point attacks, focus fire and both movement directions through loop 240",
    )
    p.add_argument(
        "--follow", action="store_true", help="continue the fight to loop 480"
    )
    args = p.parse_args()
    motion_hash = None
    if args.motion:
        motion_hash = sha256(args.motion)
        args.lane_model = json.loads(args.motion.read_bytes())
    if args.dispatcher:
        if not args.caps or not all(
            math.isfinite(cap) and cap > 0 for cap in args.caps
        ):
            p.error("--dispatcher needs three positive finite --caps")
    elif args.caps:
        p.error("--caps requires --dispatcher")
    if args.intercept_banelings and (
        not (args.guards or args.dispatcher) or args.adaptive
    ):
        p.error(
            "--intercept-banelings requires --guards or --dispatcher without --adaptive"
        )
    if args.compare_types and (not args.guards or args.adaptive):
        p.error("--compare-types requires --guards without --adaptive")
    if args.press and args.retreat:
        p.error("use --feint for a brief retreat followed by pressure")
    if args.adaptive and not args.guards:
        p.error("--adaptive requires --guards")
    args.map = MAP
    args.race = {"P": "Protoss", "T": "Terran", "Z": "Zerg"}[args.matchup[0]]
    weights = args.folder / "targets.json"
    model_hash = sha256(weights)
    data_hash = sha256(args.data)
    if (
        model_hash
        != json.loads((args.folder / "validation.json").read_bytes())["model_sha256"]
    ):
        raise ValueError("unverified weights")
    if (
        data_hash
        != json.loads((args.folder / "coverage.json").read_bytes())["data_sha256"]
    ):
        raise ValueError("training weapon data differs")
    names, weapons = catalog(args.data)
    model = json.loads(weights.read_bytes())["networks"]["history"]
    torch.set_num_threads(1)
    with (
        tempfile.TemporaryDirectory(dir=args.output.parent) as tmp,
        client(args.home.resolve(), tmp) as rpc,
    ):
        trials = run(rpc, args, names, weapons, model, Path(tmp))
    save(
        args.output,
        json.dumps(
            {
                "build": BUILD,
                "map_sha256": sha256(args.home / "Maps" / MAP),
                "model_sha256": model_hash,
                "motion_sha256": motion_hash,
                "data_sha256": data_hash,
                "trials": trials,
                "reset": RESET,
                "dispatcher_sha256": sha256(args.dispatcher)
                if args.dispatcher
                else None,
                "guards_sha256": sha256(args.guards) if args.guards else None,
                "case": {
                    k: v
                    for k, v in vars(args).items()
                    if not isinstance(v, Path) and k != "lane_model"
                },
            }
        ),
    )


if __name__ == "__main__":
    main()
