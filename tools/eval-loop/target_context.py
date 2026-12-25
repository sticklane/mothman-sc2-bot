"""Build local target alternatives before an attack. One example per group input."""

import gzip
import json
import math
from collections import Counter, defaultdict

from drill_comparison import unit
from interactions import form
from map_orders import AIRBORNE, MOBILE, pro_games
from role_orders import MELEE, RANGED, STRUCTURES

RADIUS = 12
STRIDE = 240
FRESH = 90
# Do not reuse the birth position of structures that can relocate.
FIXED = {n for n in STRUCTURES if not n.endswith("flying")} - {
    "barracks",
    "factory",
    "starport",
    "commandcenter",
    "orbitalcommand",
    "planetaryfortress",
    "spinecrawler",
    "sporecrawler",
}
OPTIONS = MOBILE | FIXED
ACTORS = MELEE | RANGED


def catalog(path):
    from s2clientprotocol import sc2api_pb2 as sc

    items = sc.Response.FromString(path.read_bytes()).data.units
    names = {u.unit_id: unit(u.name) for u in items}
    weapons = {}
    for u in items:
        name = names[u.unit_id]
        if name in OPTIONS:
            weapons[name] = [
                max((w.range for w in u.weapons if w.type in (target, 3)), default=0.0)
                for target in (1, 2)
            ]
    if not weapons:
        raise ValueError("missing weapon data")
    return names, weapons


def reach(weapons, actor, victim):
    ground, air = weapons.get(actor, (0.0, 0.0))
    return (
        max(ground, air)
        if victim == "colossus"
        else air
        if victim in AIRBORNE
        else ground
    )


def context(actors, opponents, weapons):
    """For each type retain the most accessible individual, independent of target."""
    best = {}
    counts = Counter()
    for name, x, y in opponents:
        if name not in OPTIONS:
            continue
        distances = []
        for actor, ax, ay in actors:
            rng = reach(weapons, actor, name)
            if rng > 0:
                d = math.hypot(ax - x, ay - y)
                if d <= RADIUS:
                    distances.append((d, d - rng))
        if not distances:
            continue
        # Tracker points lack radii. One tile is a common approximation for
        # both replay and live samples, never a firing authorization.
        support = sum(edge <= 1 for _, edge in distances)
        distance = min(d for d, _ in distances)
        counts[name] += 1
        key = (-support, distance)
        if name not in best or key < best[name]:
            best[name] = key
    return [
        [name, round(dist, 3), -neg, counts[name]]
        for name, (neg, dist) in sorted(best.items())
    ]


def previous(tags, log, tick):
    recent = [log[k] for k in tags if k in log and 0 < tick - log[k][0] <= 90]
    if not recent:
        return "unknown", None
    latest = max(c[0] for c in recent)
    orders = {(order, tag) for t, order, tag in recent if t == latest}
    return next(iter(orders)) if len(orders) == 1 else ("mixed", None)


def example(mu, actors, opponents, weapons, prior, label):
    choices = context(actors, opponents, weapons)
    if not choices:
        return None
    names = Counter(name for name, _, _ in actors)
    actor = min(names, key=lambda name: (-names[name], name))
    return {
        "matchup": mu,
        "actor": actor,
        "size": len(actors),
        "previous": prior,
        "options": choices,
        "choice": label,
    }


def pro_rows(data, actions, side, mu, weapons, counts):
    units = {int(k): u for k, u in data["units"].items()}
    frames = defaultdict(dict)
    for t, k, x, y in data["positions"]:
        frames[t][k] = (x, y)

    def alive(tag, owner, tick):
        u = units.get(tag)
        if u and u[0] == owner and u[1] <= tick and (u[5] is None or u[5] > tick):
            return unit(form(u, tick))

    static = [
        (k, (u[3], u[4]))
        for k, u in units.items()
        if u[0] == 3 - side and unit(u[2]) in FIXED
    ]
    log = {}
    blink = {}
    for tick, owner, tags, order, target, point in sorted(actions, key=lambda a: a[0]):
        if (
            owner != side
            or not tags
            or order not in ("target", "attack", "blink", "move", "hold")
        ):
            continue
        prior, old = previous(tags, log, tick)
        for tag in tags:
            log[tag] = (tick, order, target if order == "target" else None)
            if order == "blink" and point:
                blink[tag] = tick, point
        if order not in ("attack", "target"):
            continue
        counts["selected_attacks"] += 1
        sample = (tick - 1) // STRIDE * STRIDE
        if sample not in frames:
            continue
        frame = frames[sample]
        actors = []
        for tag in sorted(set(tags).intersection(frame)):
            name = alive(tag, side, tick)
            if name not in ACTORS:
                continue
            x, y = frame[tag]
            if name == "stalker" and tag in blink:
                at, (bx, by) = blink[tag]
                if sample < at < tick and tick - at <= 90:
                    scale = min(1.0, 8 / max(1, math.hypot(bx - x, by - y)))
                    x, y = x + scale * (bx - x), y + scale * (by - y)
            actors.append((name, x, y))
        if not actors:
            continue
        counts["located_group"] += 1
        enemies = [
            (name, *pos)
            for k, pos in frame.items()
            if (name := alive(k, 3 - side, tick)) in OPTIONS
        ]
        enemies.extend(
            (name, *pos)
            for k, pos in static
            if k not in frame and (name := alive(k, 3 - side, tick)) in FIXED
        )
        label = (
            "point" if order == "attack" else alive(target, 3 - side, tick) or "unknown"
        )
        row = example(mu, actors, enemies, weapons, prior, label)
        if row:
            yield dict(
                row,
                tick=tick,
                side=side,
                age=tick - sample,
                prior_target=alive(old, 3 - side, tick),
            )


def mine(runtime, weapons, path):
    counts = Counter()
    with gzip.open(path, "xt") as stream:
        for digest, sides, data, commands in pro_games(runtime):
            counts["games"] += 1
            with gzip.open(commands) as f:
                actions = json.load(f)
            for side, mu, split, _ in sides:
                for row in pro_rows(data, actions, side, mu, weapons, counts):
                    counts[split] += 1
                    print(
                        json.dumps(
                            dict(row, replay=digest, split=split, build=data["build"]),
                            separators=(",", ":"),
                        ),
                        file=stream,
                    )
    return counts


def drill(path):
    from drill_orders import observation
    from duel_advisor import classified
    from guard_focus import load_capture
    from native_opening import sha256

    (run,) = json.loads(path.read_bytes())["scenarios"]
    wire, frames, _ = load_capture(path, 4)
    names, weapons = catalog(wire / "data.pb")
    (replay,) = (path.parent / "replays").glob("*.SC2Replay")
    digest = sha256(replay)
    last_tick = None
    observed = {}

    def visible(tick):
        nonlocal last_tick, observed
        if tick != last_tick:
            obs = observation({"path": wire, "side": 1}, tick).observation
            observed = {
                u.tag: u
                for u in obs.raw_data.units
                if u.alliance == 4
                and u.display_type == 1
                and u.health > 0
                and u.cloak != 1
            }
            last_tick = tick
        return observed

    def position(u):
        return (names.get(u.unit_type), u.pos.x, u.pos.y)

    rows = []
    log = {}
    attacks = 0
    for tick, _, tags, order, target, _ in classified(run["p1_command_log"], visible):
        if tick not in frames:
            continue
        prior, old = previous(tags, log, tick)
        for tag in tags:
            log[tag] = (tick, order, target if order == "target" else None)
        if order not in ("target", "attack"):
            continue
        attacks += 1
        actors = [
            position(u)
            for k in tags
            if (u := frames[tick].get(k)) and names[u.unit_type] in ACTORS
        ]
        if not actors:
            continue
        enemies = visible(tick)
        label = (
            "point"
            if order == "attack"
            else names.get(enemies[target].unit_type, "unknown")
        )
        row = example(
            run["race"][0] + "v" + run["enemy_race"][0],
            actors,
            map(position, enemies.values()),
            weapons,
            prior,
            label,
        )
        if row:
            rows.append(
                dict(
                    row,
                    tick=tick,
                    replay=digest,
                    split="drill",
                    age=0,
                    prior_target=names.get(enemies[old].unit_type)
                    if old in enemies
                    else None,
                )
            )
    meta = {
        "path": str(path),
        "scenario": run["id"],
        "bot": run["p1_bot"],
        "attacks": attacks,
        "scored": len(rows),
        "trade": run["p2_lost_val"] - run["p1_lost_val"],
        "winner": run["winner"],
    }
    return digest, meta, rows
