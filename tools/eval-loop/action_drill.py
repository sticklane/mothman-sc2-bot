"""Branch consecutive reload decisions in a reconstructed SC2 fight. Keep the scheduler active."""

import argparse
import json
import math
import tempfile
from pathlib import Path

from native_opening import sha256
from observe_workers import BUILD, client
from play_review import save
from recipient_exchange import features, outcome, recipients
from recipient_weapons import DIRECT_ATTACK, catalogue, visible, weapons, xy
from recipient_weapons import features as weapon_features
from scheduled_formation import END, MAP, STEP, formation, trial
from volley_controller import ScheduledGuards

ARMS = ("hold", "step", "switch")


def choose(units, types, tags):
    """Choose the most wounded reloading shooter with two reachable targets."""

    def reachable(actor, target):
        return any(w["range_margin"] >= 0 for w in weapons(types, actor, target) or ())

    foes = {k: u for k, u in units.items() if u.alliance == 4 and u.health > 0}
    options = []
    for tag in tags:
        actor = units[tag]
        if actor.weapon_cooldown <= 0 or len(actor.orders) != 1:
            continue
        order = actor.orders[0]
        target = foes.get(order.target_unit_tag)
        if (
            order.ability_id not in DIRECT_ATTACK
            or not target
            or not reachable(actor, target)
        ):
            continue
        kind = types[actor.unit_type]
        if not kind.movement_speed:
            continue
        others = [
            u for u in foes.values() if u.tag != target.tag and reachable(actor, u)
        ]
        if not others:
            continue
        x, y = xy(actor.pos)
        dx, dy = x - target.pos.x, y - target.pos.y
        distance = math.hypot(dx, dy)
        if not distance:
            continue
        size = 2 * actor.radius
        point = (x + size * dx / distance, y + size * dy / distance)
        alt = min(
            others,
            key=lambda u: (
                u.health + u.shield,
                math.dist(xy(actor.pos), xy(u.pos)),
                u.tag,
            ),
        )
        options.append(
            (
                (actor.health + actor.shield) / (actor.health_max + actor.shield_max),
                tag,
                target.tag,
                alt.tag,
                point,
            )
        )
    return min(options)[1:] if options else None


class Branch(ScheduledGuards):
    capture_weapons = False
    omit_at = None

    def __init__(self, args, folder, arm):
        super().__init__(args.before.resolve(), folder, args.caps)
        self.arm = arm
        self.decisions = []
        self.previous = None
        self.visible_foes = {}
        self.warmup = args.warmup

    def __call__(self, rpc, obs, tags):
        from s2clientprotocol import sc2api_pb2 as sc

        units = visible(obs)
        if self.previous is None:
            self.start = obs.game_loop
            self.data = catalogue(
                rpc(data=sc.RequestData(unit_type_id=True, effect_id=True)).data
            )
            self.pathing = rpc(
                game_info=sc.RequestGameInfo()
            ).game_info.start_raw.pathing_grid
            # Prices are outcome labels only. Record the starting roster even
            # when a tile is fogged before a unit subsequently comes into view.
            self.costs = {
                u.tag: (
                    self.data[0][u.unit_type].mineral_cost,
                    self.data[0][u.unit_type].vespene_cost,
                )
                for u in obs.raw_data.units
                if u.unit_type in self.data[0] and u.alliance in (1, 4)
            }
        n = obs.game_loop - self.start
        self.visible_foes[n] = sorted(t for t, u in units.items() if u.alliance == 4)
        orders = []
        index = len(self.decisions)
        earliest = self.warmup if not index else self.decisions[-1][0][0] + 12
        if index < len(self.arm) and earliest <= n <= END - 48:
            choice = choose(units, self.data[0], tags)
            if choice:
                actor, target, alt, point = choice
                action = self.arm[index]
                state = weapon_features(
                    obs,
                    self.data,
                    {actor: target},
                    previous=self.previous,
                    pathing=self.pathing,
                )
                self.decisions.append(((n, actor, target, alt, point), state))
                # In all arms the chosen unit leaves group planning for one tick.
                # The baseline continues its existing attack without a new order.
                tags = [t for t in tags if t != actor]
                if action == "step":
                    orders = [
                        {
                            "units": [actor],
                            "ability": 16,
                            "x": point[0],
                            "y": point[1],
                            "point": True,
                        }
                    ]
                if action == "switch":
                    orders = [{"units": [actor], "ability": 23, "target": alt}]
        self.previous = obs
        return super().__call__(rpc, obs, tags, orders=orders)


def check_prefix(hold, arm, at):
    tick = hold["start_tick"] + at
    if any(arm[k] != hold[k] for k in ("prefix", "start_tick", "ours", "theirs")):
        raise ValueError("different starting formations")
    for t in range(0, at + 1, STEP):
        if any(arm[k][t] != hold[k][t] for k in ("frames", "visible_foes")):
            raise ValueError("pre-command observations differ")

    def deaths(a):
        return {k: t for k, t in a["deaths"].items() if t <= at}

    if deaths(arm) != deaths(hold):
        raise ValueError("prior deaths differ")
    if [x for x in arm["commands"] if x[0] < tick] != [
        x for x in hold["commands"] if x[0] < tick
    ]:
        raise ValueError("prior actions differ")


def validate(arms, choice):
    at, actor, target, alt, point = choice
    hold = arms["hold"]
    tick = hold["start_tick"] + at
    if hold["frames"][at][actor][4] != target or target == alt:
        raise ValueError("missing distinct direct attack")
    for name, arm in arms.items():
        check_prefix(hold, arm, at)
        orders = recipients(dict(arm["commands"]).get(tick, []))
        cmd = orders.pop(actor, None)
        if name == "hold":
            if cmd is not None:
                raise ValueError("baseline interrupted")
        elif not cmd or cmd["queued"]:
            raise ValueError(f"{name} suppressed or queued")
        elif name == "step" and (
            cmd["ability"] != 16 or math.dist((cmd["x"], cmd["y"]), point) > 1e-4
        ):
            raise ValueError("step changed")
        elif name == "switch" and (
            cmd["ability"] not in DIRECT_ATTACK or cmd["target"] != alt
        ):
            raise ValueError("switch changed")
        if orders != recipients(dict(hold["commands"]).get(tick, [])):
            raise ValueError("unrelated orders changed")


def score(arm, at, actor, span, costs):
    result = outcome(arm, at, [actor], span)
    if result is None:
        return None
    end = END if span is None else at + span
    for side, label in (("ours", "lost"), ("theirs", "killed")):
        dead = [k for k in arm[side] if at < arm["deaths"].get(k, END + 1) <= end]
        for i, resource in enumerate(("minerals", "gas")):
            result[f"{resource}_{label}"] = sum(costs[k][i] for k in dead)
    return result


def example(arms, choice, costs, *, origin=None):
    validate(arms, choice)
    at, actor, _, alt, point = choice
    hold = arms["hold"]
    frame = hold["frames"][at]
    if alt not in hold["theirs"] or choice[2] not in hold["theirs"]:
        raise ValueError("non-roster target")
    if origin is None:
        origin = at
    rows = features(hold, at, [actor])
    rows[0].update(
        alternative_hp=frame[alt][0],
        alternative_distance=math.dist(frame[actor][2:4], frame[alt][2:4]),
        step_size=math.dist(frame[actor][2:4], point),
    )
    return {
        "changed": True,
        "relative": at,
        "tick": hold["start_tick"] + at,
        "features": rows,
        "weapon_state": hold["weapon_state"],
        "outcomes": {
            name: {
                key: score(arm, origin, actor, span, costs)
                for key, span in (
                    (("16", 16), ("48", 48), ("final", None))
                    if origin == at
                    else (("final", None),)
                )
            }
            for name, arm in arms.items()
        },
    }


def run(rpc, args, units, folder):
    trials = {}

    def play(actions):
        guard = Branch(args, folder, actions)
        try:
            arm = trial(rpc, args, units, guard, bool(trials))
        finally:
            guard.close()
        if actions and not guard.decisions:
            raise ValueError("no qualifying reload")
        arm.update(visible_foes=guard.visible_foes, decisions=guard.decisions)
        if guard.decisions:
            arm["weapon_state"] = guard.decisions[-1][1]
        return arm, guard.costs

    first = [(a,) for a in ARMS]
    for actions in first:
        arm, costs = play(actions)
        trials[actions] = arm
    choice, state = trials[first[0]]["decisions"][0]
    if any(a["decisions"] != [(choice, state)] for a in trials.values()):
        raise ValueError("different first decisions")
    row = example({a: trials[a,] for a in ARMS}, choice, costs)
    if args.two_step or args.controller:
        controller, _ = play(())
        check_prefix(trials[first[0]], controller, choice[0])
        trials[()] = controller
        row["controller"] = {
            "final": score(controller, choice[0], choice[1], None, costs)
        }
    if args.two_step:
        row["continuations"] = {}
        for a in ARMS:
            # No future observations enter the first decision. A missing second
            # opportunity must reproduce the default trajectory exactly.
            second = {}
            for b in ARMS:
                arm, _ = play((a, b))
                if len(arm["decisions"]) == 1 and b == "hold" and arm == trials[a,]:
                    break
                if len(arm["decisions"]) != 2 or arm["decisions"][0] != (choice, state):
                    raise ValueError("missing second decision")
                next_choice, observed = arm["decisions"][1]
                if second and (next_choice, observed) != second["hold"]["decisions"][1]:
                    raise ValueError("different second decisions")
                check_prefix(trials[a,], arm, next_choice[0])
                trials[a, b] = second[b] = arm
            if second:
                row["continuations"][a] = example(
                    second, next_choice, costs, origin=choice[0]
                )
    for actions in reversed(trials):
        arm, prices = play(actions)
        if arm != trials[actions] or prices != costs:
            raise ValueError(f"{actions} failed to reproduce")
    return {
        "trials": {"/".join(k) or "controller": v for k, v in trials.items()},
        "choice": choice,
        "costs": costs,
        "example": row,
    }


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("home", "arena", "before", "output"):
        p.add_argument(name, type=Path)
    p.add_argument("--two-step", action="store_true")
    p.add_argument("--controller", action="store_true")
    p.add_argument(
        "--composition", help="Name in a catalog manifest of synthetic compositions"
    )
    p.add_argument("--seed", type=int)
    p.add_argument("--warmup", type=int, default=12)
    p.add_argument("--caps", type=float, nargs=3, default=(540, 260, 900))
    args = p.parse_args()
    if (
        not 0 < args.warmup <= END - 48
        or args.warmup % STEP
        or not all(math.isfinite(v) and v > 0 for v in args.caps)
    ):
        p.error("invalid observation step or budgets")
    paths = [args.arena, args.before, args.home / "Maps" / MAP]
    hashes = [sha256(f) for f in paths]
    if args.composition:
        row = json.loads(args.arena.read_bytes())[args.composition]
        units = row["units"]
    else:
        row, units = formation(args.arena, enemy_race=None)
    args.race, args.opponent_race, args.map = row["race"], row["enemy_race"], MAP
    if args.seed is None:
        args.seed = row["duel_seed"]
    args.offset = (0, 0)
    team = [u[2:] for u in units if u[0] == 1]
    args.press = [sum(a) / len(a) for a in zip(*team)]
    with (
        tempfile.TemporaryDirectory(dir=args.output.parent) as tmp,
        client(args.home.resolve(), tmp) as rpc,
    ):
        result = run(rpc, args, units, Path(tmp))
    if hashes != [sha256(f) for f in paths]:
        raise ValueError("source changed during trial")
    # Keep all versions of a source scenario together, including different seeds.
    result["example"].update(
        formation=row["id"],
        scenario=row["id"],
        seed=args.seed,
        matchup=args.race[0] + "v" + args.opponent_race[0],
    )
    result.update(
        build=BUILD,
        arena_sha256=hashes[0],
        before_sha256=hashes[1],
        map_sha256=hashes[2],
        caps=args.caps,
        units=units,
        press=args.press,
    )
    save(args.output, json.dumps(result, allow_nan=False))


if __name__ == "__main__":
    main()
