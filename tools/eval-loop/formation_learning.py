"""Learn one group decision during reload from pro orders and paired SC2 outcomes."""

import argparse
import json
import math
import tempfile
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path
from statistics import mean

from formation_drill import ACTORS, BUILD, MAP, OPPONENTS, client, play
from formation_model import ACTIONS, choose
from formation_trial import release_caps
from native_opening import sha256
from recipient_weapons import visible, xy
from volley_controller import ScheduledGuards


def center(units):
    return tuple(map(mean, zip(*(xy(u.pos) for u in units))))


def decision(obs, previous, tags, types, available):
    now = visible(obs)
    friends = [now[t] for t in tags]
    p = center(friends)
    targets = [
        u
        for u in now.values()
        if u.alliance == 4 and u.tag in previous and u.health > 0
    ]
    if not targets:
        raise ValueError("lost contact")
    q = center(targets)
    before = center([previous[u.tag] for u in targets])
    distance = math.dist(p, q)
    unit = types[friends[0].unit_type]
    foe = types[targets[0].unit_type]
    active = [
        u
        for u in friends
        if u.weapon_cooldown > 5.5
        and 16 in available.get(u.tag, ())
        and all(o.ability_id in (16, 23, 3674) for o in u.orders)
        and not u.buff_ids
    ]
    axis = [(b - a) / distance for a, b in zip(p, q)]
    targets_by_distance = sorted(targets, key=lambda u: math.dist(xy(u.pos), p))

    def reach(k):
        return max((w.range for w in k.weapons if w.type in (1, 3)), default=0.0)

    features = {
        "range": reach(unit),
        "incoming": reach(foe),
        "speed": unit.movement_speed,
        "cooldown": mean(u.weapon_cooldown for u in friends),
        "eligible": len(active) / len(tags),
        "enemy_shift": math.dist(p, q) - math.dist(p, before),
        "range_gap": math.dist(p, xy(targets_by_distance[0].pos)) - reach(unit),
        "spread": mean(math.dist(xy(u.pos), p) for u in friends),
    }
    commands = {}
    for action, sign in (("forward", 1), ("back", -1)):
        orders = []
        for u in active:
            length = min(
                2 * u.radius, (u.weapon_cooldown - 5.5) * unit.movement_speed / 16
            )
            x, y = [a + sign * length * v for a, v in zip(xy(u.pos), axis)]
            orders.append(
                {"units": [u.tag], "ability": 16, "point": True, "x": x, "y": y}
            )
        commands[action] = orders
    return {
        "features": features,
        "nearest": types[targets_by_distance[0].unit_type].name.lower(),
        "commands": commands,
        "tick": obs.game_loop,
    }


class Experiment(ScheduledGuards):
    previous = None
    record = None

    def __call__(self, rpc, obs, tags):
        from s2clientprotocol import query_pb2 as q
        from s2clientprotocol import sc2api_pb2 as sc

        orders = []
        if self.previous is None:
            self.previous = visible(obs)
        elif self.record is None:
            data = rpc(data=sc.RequestData(unit_type_id=True)).data
            request = q.RequestQuery(
                abilities=[q.RequestQueryAvailableAbilities(unit_tag=t) for t in tags]
            )
            ready = {
                a.unit_tag: [v.ability_id for v in a.abilities]
                for a in rpc(query=request).query.abilities
            }
            self.record = decision(
                obs, self.previous, tags, {k.unit_id: k for k in data.units}, ready
            )
            action = self.arm
            if self.model:
                pred = choose(self.model, self.record)
                self.record["prediction"] = pred
                action = pred.get(action, action)
            orders = self.record["commands"].get(action, [])
            excluded = {t for c in orders for t in c["units"]}
            tags = [k for k in tags if k not in excluded]
            self.record["choice"] = action
        return super().__call__(rpc, obs, tags, orders=orders)


def run(args):
    args.kind, args.race = ACTORS[args.unit]
    args.map = MAP
    path = args.out / f"{args.unit}-{args.foe}-{args.shift}-{args.kite}.json"
    rows = {}
    arms = (
        ("control", "learned", "agreement")
        if args.compare
        else ("control", "pro", "learned")
        if args.model
        else ACTIONS
    )
    if args.confirm:
        arms = ("control", "agreement")
        path = (
            args.out
            / f"{args.unit}-{args.foe}-{args.pitch}-{args.shift}-{args.extra_enemies}-{args.kite}.json"
        )
    with (
        tempfile.TemporaryDirectory(dir=args.out) as tmp,
        client(args.home.resolve(), tmp) as rpc,
    ):
        for arm in (*arms, *reversed(arms)):
            g = Experiment(args.binary.resolve(), Path(tmp), args.caps)
            g.arm = arm
            g.model = args.model
            try:
                r = play(rpc, args, arm, bool(rows), g)
                r["decision"] = g.record
            finally:
                g.close()
            if rows.setdefault(arm, r) != r:
                raise ValueError(f"{path} {arm} not reproducible")
    base = rows["control"]
    for row in rows.values():
        if (
            row["at"] != base["at"]
            or row["decision"]["features"] != base["decision"]["features"]
            or any(
                row["frames"][k] != v
                for k, v in base["frames"].items()
                if k <= base["at"] + 4
            )
        ):
            raise ValueError("unmatched decision")
    with path.open("x") as f:
        json.dump(
            {
                "build": BUILD,
                "every_loop": args.every_loop,
                "extra_enemies": args.extra_enemies,
                "pitch": args.pitch,
                "seed": args.seed,
                "caps": args.caps,
                "hashes": args.hashes,
                "rows": rows,
            },
            f,
        )
    return path.name


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("home", "binary", "out"):
        p.add_argument(name, type=Path)
    p.add_argument("--jobs", type=int, default=8)
    p.add_argument("--seed", type=int, default=7129)
    p.add_argument("--wide", action="store_true")
    p.add_argument("--model", type=Path)
    p.add_argument("--pitch", type=float)
    p.add_argument(
        "--compare",
        action="store_true",
        help="Compare the fitted and pro-constrained policies",
    )
    p.add_argument("--extra-enemies", type=int, choices=(-1, 0, 1), default=0)
    p.add_argument("--every-loop", action="store_true")
    p.add_argument(
        "--confirm",
        nargs=2,
        metavar=("UNIT", "FOE"),
        help="Check the conservative decision across gaps and enemy counts",
    )
    args = p.parse_args()
    if args.compare and not args.model:
        p.error("--compare requires --model")
    if args.pitch is not None and (args.wide or not 1.4 <= args.pitch <= 2.5):
        p.error("use an intermediate pitch without --wide")
    args.caps = release_caps()
    args.out.mkdir()
    paths = [args.binary, args.home / "Maps" / MAP]
    if args.model:
        paths.append(args.model)
        args.model = json.loads(args.model.read_bytes())
    args.hashes = [sha256(f) for f in paths]
    if args.model and args.model["hashes"] != args.hashes[:2]:
        raise ValueError("training binary or map mismatch")
    cases = [
        argparse.Namespace(**vars(args), unit=u, foe=f, kite=k, shift=s)
        for u in ACTORS
        for f in OPPONENTS
        for k in (False, True)
        for s in (
            (-args.pitch / 4, args.pitch / 2)
            if args.pitch
            else (0, 1.3 if args.wide else 0.65)
        )
    ]
    if args.confirm:
        u, f = args.confirm
        if not args.model or u not in ACTORS or f not in OPPONENTS:
            p.error("--confirm requires a model and supported unit and foe")
        cases = [
            argparse.Namespace(
                **(
                    vars(args)
                    | {
                        "unit": u,
                        "foe": f,
                        "kite": False,
                        "pitch": pitch,
                        "shift": s,
                        "extra_enemies": extra,
                        "every_loop": True,
                    }
                )
            )
            for pitch in (1.55, 2.2, 2.45)
            for s in (-pitch / 4, pitch / 2)
            for extra in (-1, 1)
        ]
    with ProcessPoolExecutor(args.jobs) as pool:
        for item in pool.map(run, cases):
            print(item, flush=True)
    if args.hashes != [sha256(f) for f in paths]:
        raise RuntimeError("inputs changed")


if __name__ == "__main__":
    main()
