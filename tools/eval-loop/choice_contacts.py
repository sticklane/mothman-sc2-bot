"""Local command evidence, with no credit for unobserved actions or inferred hits."""

import gzip
import itertools
import json
import math
from bisect import bisect_left
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor

from clips import ReplayCueError, _streams
from drill_comparison import (
    EFFECTS,
    RADIUS,
    WORKER_NAMES,
    contacts,
    exclusion,
    indexed_windows,
    load,
    perspective,
    sources,
    unit,
)
from interactions import form
from pair_events import tag
from replay_commands import COMMAND, expand_commands, record_player
from volley_timing import LINKS, RANGED_SAMPLE, change

# A four-second observation window, bounded by the next position sample.
WINDOW = 90
RANGED = {unit(n) for n in RANGED_SAMPLE}


# Explicit upgrade IDs as applied by SC2. A requested upgrade alone does not
# establish the state. Only gate technology relevant to the visible roster.
TECH = [
    ({"zealot"}, 86, "Charge"),
    ({"stalker"}, 87, "BlinkTech"),
    ({"marine", "marauder"}, 15, "Stimpack"),
    ({"hightemplar"}, 52, "PsiStormTech"),
]


# Replay ability links, distinct from SC2 API ability IDs. sc2reader 1.9.0
# LotV data tables 70154/76114 and 89720/96883 bracket these builds.
BLINK_LINKS = {
    75689: 218,
    91115: 220,
    92174: 220,
    92440: 220,
    93333: 220,
    94137: 220,
    95841: 220,
}
BLINK_SIGNALS = {"single_blink_order", "group_blink_order", "attack_after_blink"}


def decode(tracker, commands, build):
    """Map full selected tags to commands. Never guess a partial selection."""
    users = {}
    minerals = set()
    for e in tracker:
        if e["_event"].endswith("SPlayerSetupEvent"):
            record_player(users, e)
        if "MineralField" in str(e.get("m_unitTypeName", "")):
            minerals.add(tag(e))
    if set(users.values()) != {1, 2} or build not in {75689, *LINKS}:
        return None
    attack = 45 if build == 75689 else LINKS[build]
    move = 42 if build == 75689 else 43
    groups = {uid: [set() for _ in range(11)] for uid in users}
    out = []
    for e in expand_commands(commands):
        uid = (e.get("_userid") or {}).get("m_userId")
        if uid not in users:
            continue
        if e["_event"].endswith((".SSelectionDeltaEvent", ".SControlGroupUpdateEvent")):
            # Replays emit explicit edits for stolen tags on the same loop.
            # Eagerly stealing here would apply the portrait removals twice.
            change(groups[uid], e, explicit_steals=True)
            continue
        if e["_event"] != COMMAND:
            continue
        side = users[uid]
        d = e.get("m_data") or {}
        target = d.get("TargetUnit") or {}
        victim = target.get("m_tag")
        point = d.get("TargetPoint")
        xy = (point["x"] / 4096, point["y"] / 4096) if point else None
        ability = e.get("m_abil") or {}
        code = ability.get("m_abilLink"), ability.get("m_abilCmdIndex")
        enemy = target.get("m_snapshotControlPlayerId") == 3 - side
        if enemy and (not ability or code == (attack, 0)):
            kind = "target"
        elif point and build in BLINK_LINKS and code == (BLINK_LINKS[build], 0):
            kind = "blink"
        elif point and code == (attack, 0):
            kind = "attack"
        elif point and (not ability or code == (move, 0)):
            kind = "move"
        elif code == (move, 2):
            kind = "hold"
        elif victim in minerals and (
            not ability or code in {(119, 0), (120, 0), (184, 0), (186, 0)}
        ):
            kind = "mineral"
        else:
            kind = "other"
        out.append(
            (e["_gameloop"], side, tuple(groups[uid][10] or ()), kind, victim, xy)
        )
    return out


def center(points):
    return tuple(sum(x) / len(points) for x in zip(*points))


def arc(ours, enemy):
    """Angular coverage of the opposing centroid, in degrees. Not a formation score."""
    if len(ours) < 3 or not enemy:
        return None
    x, y = center(enemy)
    angles = sorted(math.atan2(b - y, a - x) for a, b in ours if (a, b) != (x, y))
    if len(angles) < 3:
        return None
    gap = max(b - a for a, b in zip(angles, angles[1:] + [angles[0] + math.tau]))
    return round(math.degrees(math.tau - gap), 1)


def evidence(actors, foes, events, side):
    """Input maps full tags to (normalized unit type, x, y) at the decision tick."""
    if not actors or not foes or events is None:
        return None
    ours = [u[1:] for u in actors.values()]
    enemy = [u[1:] for u in foes.values()]
    home, away = center(ours), center(enemy)
    histories = defaultdict(list)
    victims = defaultdict(list)
    approach = []
    away_orders = []
    seen = set()
    blinks = []
    attack_scope = {"local": 0, "shared": 0, "outside_target": 0}
    for tick, owner, tags, kind, target, point in events:
        if owner != side:
            if kind == "move" and any(
                k in foes and math.dist(foes[k][1:], home) + 2 < math.dist(point, home)
                for k in tags
            ):
                away_orders.append(tick)
            continue
        if kind in ("attack", "target"):
            # Count each command once. A point order can include units from
            # several fights even if its destination is near this group.
            count = sum(k in actors for k in tags)
            if count:
                if kind == "target" and target not in foes:
                    attack_scope["outside_target"] += 1
                elif count == len(tags):
                    attack_scope["local"] += 1
                else:
                    attack_scope["shared"] += 1
        if kind == "blink":
            local = {k for k in tags if k in actors and actors[k][0] == "stalker"}
            if local:
                # A selection extending off this front is not evidence of a solo cast.
                if len(tags) == 1:
                    seen.add("single_blink_order")
                elif len(local) >= 2:
                    seen.add("group_blink_order")
                blinks.append({"tick": tick, "local": len(local), "selected": len(tags)})
        for k in tags:
            if k not in actors:
                continue
            _name, x, y = actors[k]
            if kind == "target" and target not in foes:
                continue
            histories[k].append((tick, kind))
            if kind in ("target", "attack"):
                seen.add("attack_order")
                # Count renewed orders anywhere on this Stalker line. This
                # does not establish that a Blink landed or a weapon fired.
                if blinks and blinks[0]["tick"] < tick and actors[k][0] == "stalker":
                    seen.add("attack_after_blink")
            if kind == "hold":
                seen.add("hold_link")
            if kind == "target":
                hits = victims[target]
                if any(other != k and tick - t <= 12 for t, other in hits):
                    seen.add("focus_order")
                hits.append((tick, k))
            if kind == "move":
                delta = math.dist(point, away) - math.dist((x, y), away)
                if delta > 2:
                    seen.add("withdraw_order")
                if delta < -2:
                    approach.append(tick)
    if any(0 <= t - u <= 22 for t in approach for u in away_orders):
        seen.add("pursuit_order")
    if approach:
        seen.add("approach_order")
    for k, h in histories.items():
        for (t, a), (v, b) in itertools.pairwise(h):
            if (
                actors[k][0] in WORKER_NAMES
                and a == "mineral"
                and b in ("move", "attack", "target")
                and 0 < v - t <= 45
            ):
                seen.add("mineral_redirect")
        if actors[k][0] not in RANGED:
            continue
        for (t, a), (u, b), (v, c) in zip(h, h[1:], h[2:]):
            if (
                t < u < v
                and v - t <= 45
                and a in ("attack", "target")
                and b == "move"
                and c in ("attack", "target")
            ):
                seen.add("attack_move_attack")
    return {
        "actions": sorted(seen),
        "blink_orders": blinks,
        "attack_scope": attack_scope,
        "selected": len(histories),
        "actors": len(actors),
        "arc": arc(ours, enemy),
        "gap": round(min(math.dist(a, b) for a in ours for b in enemy), 2),
    }


def sampled_form(data, unit_record, tag, tick):
    overrides = data.get("position_forms")
    if overrides and (name := overrides.get(f"{tick}/{tag}")):
        return name
    return form(unit_record, tick)


def positions(data):
    pts = defaultdict(dict)
    units = data["units"]
    for t, k, x, y in data["positions"]:
        u = units[k] if k in units else units[str(k)]
        pts[t][k] = (u[0], unit(sampled_form(data, u, k, t)), x, y)
    return pts


def front(pts, xy, side):
    return {
        k: u[1:]
        for k, u in pts.items()
        if u[0] == side and math.dist(xy, u[2:]) <= RADIUS
    }


def consequences(events, t, side, ours, theirs):
    # Follow the original tags even if they leave the starting radius.
    losses = [0, 0]
    # Keep the side taking the loss as the index throughout. An absent
    # killer tag is different from a known killer outside this front.
    by_roster = [0, 0]
    by_other = [0, 0]
    by_unknown = [0, 0]
    products = set()
    for tick, kind, owner, actor, target, *_, name in events:
        if not t <= tick < t + WINDOW:
            continue
        if kind == "kill":
            if target in ours and owner == 3 - side:
                victim, opponents = 0, theirs
            elif target in theirs and owner == side:
                victim, opponents = 1, ours
            else:
                continue
            losses[victim] += 1
            if not actor:
                by_unknown[victim] += 1
            elif actor in opponents:
                by_roster[victim] += 1
            else:
                by_other[victim] += 1
        elif kind == "product" and actor in ours and name in EFFECTS:
            products.add(EFFECTS[name])
    return {
        "deaths": losses,
        "by_roster": by_roster,
        "by_other": by_other,
        "by_unknown": by_unknown,
        "products": sorted(products),
    }


def participant_context(units, points, group, opponents, side, tick, xy, prior, events):
    """Report incomplete sampling without adding speculative units to the lineup.

    A group order is intent. Only a credited kill at this site confirms
    involvement, and even that does not locate the shooter at the start.
    """
    def alive(k, owner, at):
        u = units.get(k)
        return u and u[0] == owner and u[1] <= at and (u[5] is None or at < u[5])

    def counts(tags):
        return dict(Counter(unit(form(units[k], tick)) for k in tags))

    selected = set()
    for at, owner, tags, kind, target, point in prior or ():
        if owner != side or not tick - WINDOW <= at < tick:
            continue
        if kind == "target":
            if target not in opponents or not alive(target, 3 - side, at):
                continue
        elif kind != "attack" or not point or math.dist(point, xy) > RADIUS:
            continue
        selected.update(
            k for k in tags
            if k not in group and alive(k, side, at) and alive(k, side, tick)
        )

    casualties, shooters = set(), set()
    for at, kind, owner, actor, victim, x, y, _ in events:
        if kind != "kill" or not tick <= at < tick + WINDOW or math.dist(xy, (x, y)) > RADIUS:
            continue
        if owner == side and actor not in group and alive(actor, side, tick):
            shooters.add(actor)
        if owner == 3 - side and victim not in group and alive(victim, side, tick):
            casualties.add(victim)

    # Preserve both sets. A single tag may have killed and then died.
    confirmed = shooters | casualties
    return {
        "prior": None if prior is None else {
            "unlocated": counts(selected.difference(points)),
            "elsewhere": counts(selected.intersection(points)),
        },
        "after": {
            "unlocated": counts(confirmed.difference(points)),
            "elsewhere": counts(confirmed.intersection(points)),
            "deaths": counts(casualties),
            "killers": counts(shooters),
            "ordered": None if prior is None else counts(selected & confirmed),
        },
    }


def pro_file(task):
    play, folder, cache, key, raw, replay = task
    g = load(play, key)
    if exclusion(g):
        return {"key": key, "excluded": exclusion(g), "rows": []}
    path = cache / (key[3:] + ".gz") if cache else None
    commands = None
    if path and path.is_file():
        with gzip.open(path) as f:
            tracker, actions = json.load(f)
        commands = decode(tracker, actions, g["build"])
    elif replay and g["build"] in LINKS:
        try:
            with _streams(replay) as (archive, h, protocol):
                if h["m_version"]["m_baseBuild"] != g["build"]:
                    raise ValueError("Wrong build for " + key)
                commands = decode(
                    protocol.decode_replay_tracker_events(
                        archive.read_file("replay.tracker.events")
                    ),
                    protocol.decode_replay_game_events(
                        archive.read_file("replay.game.events")
                    ),
                    g["build"],
                )
        except ReplayCueError:
            commands = None
    if not (folder / (key + ".json")).is_file():
        return {"key": key, "excluded": "missing interaction index", "rows": []}
    pairs, _ = indexed_windows(folder, key, g, RADIUS)
    data = json.loads((folder / (key + ".json")).read_text())
    pts = positions(data)
    units = {int(k): u for k, u in data["units"].items()}
    event_times = [e[0] for e in data["events"]]
    times = [e[0] for e in commands or []]
    rows = []
    for s in contacts(key, g, raw, pairs):
        t = s["loop"]
        if t + WINDOW > g["end"]:
            continue
        events = (
            commands[bisect_left(times, t) : bisect_left(times, t + WINDOW)]
            if commands is not None
            else None
        )
        prior = (
            commands[bisect_left(times, t - WINDOW) : bisect_left(times, t)]
            if commands is not None
            else None
        )
        local_events = data["events"][
            bisect_left(event_times, t) : bisect_left(event_times, t + WINDOW)
        ]
        a, b = [front(pts[t], s["xy"], i) for i in (1, 2)]
        if not a or not b:
            continue
        context = [
            participant_context(units, pts[t], ours, foes, side, t, s["xy"], prior, local_events)
            for side, ours, foes in ((1, a, b), (2, b, a))
        ]
        for side, our, opp in ((1, a, b), (2, b, a)):
            view = perspective(dict(s, worker_losses=[0, 0]), side)
            rows.append(
                {
                    "t": t,
                    "xy": s["xy"],
                    "side": side,
                    "role": view["role"],
                    "parallel": s["parallel"],
                    "match": g["bases"][str(side)][0]
                    + "v"
                    + g["bases"][str(3 - side)][0],
                    "own": s["armies"][side - 1],
                    "enemy": s["armies"][2 - side],
                    "upgrades": s["upgrades"][side - 1],
                    "opposing": s["upgrades"][2 - side],
                    "evidence": evidence(our, opp, events, side),
                    "participants": {"own": context[side - 1], "enemy": context[2 - side]},
                    "after": consequences(local_events, t, side, our, opp),
                }
            )
    return {
        "key": key,
        "year": g["year"],
        "patch": g["patch"],
        "build": g["build"],
        "commands": commands is not None,
        "rows": rows,
    }


def pro_index(play, folder, cache, out, jobs=4):
    effects = json.loads((folder / "effects.json").read_text())
    keys = sorted(
        {r["key"] for r in json.loads((play / "players.json").read_text())["rows"]}
    )
    paths = (
        sources(play)
        if not cache or any(not (cache / (k[3:] + ".gz")).exists() for k in keys)
        else {}
    )
    tasks = (
        (play, folder / "pairs", cache, k, effects.get(k), paths.get(k)) for k in keys
    )
    with ProcessPoolExecutor(jobs) as pool, gzip.open(out, "wt", compresslevel=1) as f:
        for n, g in enumerate(pool.map(pro_file, tasks), 1):
            f.write(json.dumps(g, separators=(",", ":")) + "\n")
            if n % 50 == 0 or n == len(keys):
                print("pro", n, flush=True)
