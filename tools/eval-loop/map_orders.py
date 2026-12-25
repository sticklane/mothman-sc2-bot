"""Recover explicit movement and combat orders alongside sparse position samples."""

import gzip
import json
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from math import dist
from pathlib import Path

from choice_contacts import decode, positions
from clips import _streams
from drill_comparison import unit as normalize_unit
from interactions import form
from loss_sources import UNITS
from pair_events import extract
from play_review import save
from support_features import support

MOBILE = {normalize_unit(k) for k in UNITS} - {"interceptor", "broodling"}


# A replay reports a command to the selection. A right click can mean
# follow for actors whose weapon cannot hit that plane. Only rule out
# known mismatches, leaving ambiguous forms and temporary effects alone.
GROUND_WEAPONS = frozenset(
    [
        "zergling",
        "roach",
        "ravager",
        "ultralisk",
        "baneling",
        "broodlord",
        "lurkermpburrowed",
        "zealot",
        "darktemplar",
        "adept",
        "immortal",
        "colossus",
        "oracle",
        "marauder",
        "reaper",
        "hellion",
        "hellbat",
        "siegetank",
        "siegetanksieged",
        "banshee",
        "scv",
        "drone",
        "probe",
    ]
)
AIRBORNE = frozenset(
    [
        "overlord",
        "overlordtransport",
        "overseer",
        "overseersiegemode",
        "mutalisk",
        "corruptor",
        "broodlord",
        "viper",
        "oracle",
        "voidray",
        "phoenix",
        "carrier",
        "tempest",
        "mothership",
        "observer",
        "observersiegemode",
        "warpprism",
        "warpprismphasing",
        "medivac",
        "banshee",
        "liberator",
        "liberatorag",
        "raven",
        "battlecruiser",
        "vikingfighter",
    ]
)


def target_evidence(data, side, tag, tick, actor):
    units = data["units"]
    victim = units.get(tag) or units.get(str(tag))
    if not victim or victim[0] != 3 - side or victim[1] > tick:
        return {}
    name = normalize_unit(form(victim, tick))
    labels = {"target_kind": name}
    if actor in GROUND_WEAPONS and name in AIRBORNE:
        labels["incompatible_target"] = True
    return labels


def read_replay(job):
    path, side, out = job
    dest = out / (path.stem + ".gz")
    if dest.is_file():
        return "cached"
    try:
        with _streams(path) as (a, h, protocol):
            tracker = list(
                protocol.decode_replay_tracker_events(
                    a.read_file("replay.tracker.events")
                )
            )
            orders = decode(
                tracker,
                protocol.decode_replay_game_events(a.read_file("replay.game.events")),
                h["m_version"]["m_baseBuild"],
            )
            data = extract(tracker, ())
            if orders is None:
                return "unknown protocol"
            data["actions"] = [
                o
                for o in orders
                if o[1] == side
                and o[3] in ("move", "attack", "target", "hold", "blink")
                and o[2]
            ]
            data["end"] = h["m_elapsedGameLoops"]
            tmp = dest.with_suffix(".part")
            with gzip.open(tmp, "wt", compresslevel=1) as f:
                json.dump(data, f, separators=(",", ":"))
            tmp.replace(dest)
            return "ok"
    except Exception as error:  # noqa: BLE001
        return f"{type(error).__name__} {str(error)[:100]}"


def ingest(ladder, replays, out):
    from collections import Counter

    out.mkdir(exist_ok=True, parents=True)
    games = {r["replay"]: r["side"] for r in json.loads(ladder.read_bytes())}
    with ProcessPoolExecutor(6) as pool:
        print(
            Counter(
                pool.map(
                    read_replay,
                    [
                        (replays / f"{mid}.SC2Replay", side, out)
                        for mid, side in sorted(games.items(), reverse=True)
                    ],
                )
            ),
            flush=True,
        )


def landmarks(units, *, spawn_only=False):
    """Number observed base sites by first start. Rebuilding preserves the ordinal."""
    result = {1: [], 2: []}
    for side, t, name, x, y, *_ in sorted(units.values(), key=lambda r: r[1]):
        if side not in result or name not in ("Hatchery", "Nexus", "CommandCenter"):
            continue
        if spawn_only and result[side]:
            continue
        point = x + 0.5, y + 0.5
        if all(dist(point, site) > 5 for _, site in result[side]):
            result[side].append((t, point))
    return result


BASE_RADIUS = 12
LANE_EDGE = 0.12


def zone(point, side, t, sites):
    """Describe a position using only sites started by the observation time."""
    home, away = sites[side][0][1], sites[3 - side][0][1]
    closest = min(
        (dist(point, site), team, i)
        for team in (side, 3 - side)
        for i, (tick, site) in enumerate(sites[team], 1)
        if tick <= t
    )
    distance, team, number = closest
    if distance <= BASE_RADIUS:
        return ("own" if team == side else "enemy") + f" base {number}"
    dx, dy = away[0] - home[0], away[1] - home[1]
    x, y = point[0] - home[0], point[1] - home[1]
    norm = dx * dx + dy * dy
    along = (x * dx + y * dy) / norm
    lateral = (y * dx - x * dy) / norm
    band = "home" if along < 1 / 3 else "far" if along > 2 / 3 else "middle"
    lane = (
        "left" if lateral > LANE_EDGE else "right" if lateral < -LANE_EDGE else "center"
    )
    return f"{band} {lane}"


def motion(point, past, goal, side, sites):
    """Express position, travel and remaining order offset in spawn-distance units."""
    home, away = sites[side][0][1], sites[3 - side][0][1]
    dx, dy = away[0] - home[0], away[1] - home[1]
    norm = dx * dx + dy * dy

    def project(start, end):
        x, y = end[0] - start[0], end[1] - start[1]
        return (x * dx + y * dy) / norm, (y * dx - x * dy) / norm

    return (
        *project(home, point),
        past is not None,
        *project(past or point, point),
        goal is not None,
        *project(point, goal or point),
        BASE_RADIUS / norm**0.5,
    )


def contact(point, tag, allies, enemies):
    """Local mobile units at the sample tick. Tracker positions can be sparse."""

    nearby = [(d, name) for name, xy in enemies if (d := dist(point, xy)) <= 12]
    friends = sum(other != tag and dist(point, xy) <= 12 for other, xy in allies)
    distance, kind = min(nearby, default=(float("inf"), None))
    return (
        kind,
        sum(distance > r for r in (2, 4, 6, 8, 10, 12)),
        friends.bit_length(),
        len(nearby).bit_length(),
    )


def click_direction(origin, goal, opponents):
    """Project a future move click onto the nearest contact at observation time."""
    if not opponents or goal == origin:
        return None
    distance, enemy = min((dist(origin, p), p) for p in opponents)
    if not 0 < distance <= 12 or dist(origin, goal) == 0:
        return None
    x, y = origin
    a, b = goal[0] - x, goal[1] - y
    dx, dy = enemy[0] - x, enemy[1] - y
    dot = a * dx + b * dy
    if abs(dot) <= abs(a * dy - b * dx):
        return "lateral"
    return "forward" if dot > 0 else "back"


HISTORY = (
    "recent_orders",
    "selection",
    "recency",
    "repeat",
    "move",
    "attack",
    "target",
    "hold",
)


def order_history(orders, tick):
    """Represent the last completed sample interval. No future orders or target outcomes."""
    if not orders:
        return (0.0,) * len(HISTORY)
    recent = sorted(orders)
    at, kind, n = recent[-1]
    return (
        min(1.0, len(recent) / 8),
        min(1.0, n / 16),
        1 - (tick - at) / 240,
        float(len(recent) > 1 and recent[-2][1] == kind),
        *(float(kind == k) for k in HISTORY[4:]),
    )


def records(
    data,
    orders,
    side,
    end,
    mu,
    *,
    with_motion=False,
    worker_orders=False,
    spawn_only=False,
    with_support=False,
    with_history=False,
):
    sites = landmarks(data["units"], spawn_only=spawn_only)
    if (
        any(not a or a[0][0] != 0 for a in sites.values())
        or sites[1][0][1] == sites[2][0][1]
    ):
        return
    frames = positions(data)
    by_tick = defaultdict(list)
    prior = defaultdict(dict)
    previous_orders = defaultdict(list)
    allowed = {"attack", "target", "move", "hold"}
    allowed.add("mineral" if worker_orders else "blink")
    for t, owner, tags, kind, target, point in orders:
        if owner == side and tags and kind in allowed:
            sampled = (t + 239) // 240 * 240
            if with_history:
                for tag in tags:
                    previous_orders[sampled, tag].append((t, kind, len(tags)))
            if sampled - t <= 90:
                for tag in tags:
                    if prior[sampled].get(tag, (-1,))[0] < t:
                        prior[sampled][tag] = (t, kind, point)
            by_tick[(t - 1) // 240 * 240].append((t, tags, kind, target, point))
    for tick, frame in frames.items():
        if tick + 90 > end:
            continue
        future = frames.get(tick + 240, {})
        first = {}
        for at, tags, kind, target, point in sorted(
            by_tick.get(tick, ()), key=lambda o: o[0]
        ):
            if at > tick + 90:
                break
            for tag in tags:
                first.setdefault(tag, (at, kind, target, point))
        opponents = [
            v[2:] for v in frame.values() if v[0] == 3 - side and v[1] in MOBILE
        ]
        if with_motion:
            friends = [
                (k, v[2:]) for k, v in frame.items() if v[0] == side and v[1] in MOBILE
            ]
            enemies = [
                (v[1], v[2:])
                for v in frame.values()
                if v[0] == 3 - side and v[1] in MOBILE
            ]
        if with_motion and with_support:
            group = [(k, frame[k][1], p) for k, p in friends]
            history = frames.get(tick - 240, {})
            last = {
                k: history[k][2:]
                for k, _ in friends
                if k in history and history[k][:2] == frame[k][:2]
            }
            orders_at_tick = {
                k: (action, dest) for k, (_, action, dest) in prior[tick].items()
            }
        for tag, (owner, name, x, y) in frame.items():
            if owner != side or name not in MOBILE:
                continue
            if worker_orders and name not in ("scv", "probe", "drone"):
                continue
            here = zone((x, y), side, tick, sites)
            _, previous, dest = prior[tick].get(tag, (0, "unknown", None))
            goal = zone(dest, side, tick, sites) if dest else None
            at, kind, target, point = first.get(tag, (None, "unobserved", None, None))
            ydata = {"location": here}
            if at is not None:
                ydata["order"] = kind
                if kind == "target":
                    ydata.update(target_evidence(data, side, target, at, name))
                if point is not None:
                    ydata["destination"] = zone(point, side, tick, sites)
                    if with_motion and spawn_only and kind == "move":
                        ydata["click_direction"] = click_direction(
                            (x, y), point, opponents
                        )
                if (
                    kind == "target"
                    and target in frame
                    and frame[target][0] == 3 - side
                ):
                    ydata["target_zone"] = zone(frame[target][2:], side, tick, sites)
            if tag in future and future[tag][:2] == (side, name):
                pos = future[tag][2:]
                ydata["arrival"] = zone(pos, side, tick, sites)
                if with_motion and spawn_only:
                    ydata["travel"] = motion(pos, (x, y), None, side, sites)[3:5]
                ydata["movement"] = (
                    "cross"
                    if ydata["arrival"] != here
                    else "local"
                    if dist(pos, (x, y)) > 1
                    else "stationary sample"
                )
            row = (
                mu,
                name,
                min(6, tick // 2688),
                tick,
                side,
                tag,
                at,
                previous,
                goal,
                any(dist((x, y), other) <= 12 for other in opponents),
                ydata,
            )

            if with_motion:
                ydata["contact"] = contact((x, y), tag, friends, enemies)
                past = frames.get(tick - 240, {}).get(tag)
                origin = past[2:] if past and past[:2] == (side, name) else None
                vector = motion((x, y), origin, dest, side, sites)
                if with_support:
                    vector += support(
                        tag, name, (x, y), group, enemies, orders_at_tick, last
                    )
                if with_history:
                    vector += order_history(previous_orders.get((tick, tag)), tick)
                yield row, vector
            else:
                yield row


def pro_games(root):
    import sqlite3
    from collections import defaultdict
    from contextlib import closing

    play = root / "play"
    with closing(
        sqlite3.connect(
            (play / "decisions/decisions.sqlite").resolve().as_uri() + "?mode=ro",
            uri=True,
        )
    ) as c:
        sides = c.execute("""select sha,side,matchup,split,duration from games join sides using(sha)
        where source='pro' and split in ('train','validation') and error='' order by split,sha,side""")
        pro = defaultdict(list)
        for sha, side, mu, split, duration in sides:
            pro[sha].append((side, mu, split, duration))
    for sha, group in pro.items():
        pair = root / "checks/archive-2028/pairs" / (sha + ".json")
        command = root / "checks/strike-1613/actions" / (sha + ".gz")
        if not (pair.exists() and command.exists()):
            continue
        yield sha, group, json.loads(pair.read_bytes()), command


def read_jobs(
    root,
    out,
    *,
    with_motion=False,
    worker_orders=False,
    spawn_only=False,
    with_support=False,
):
    for sha, group, data, command in pro_games(root):
        with gzip.open(command) as stream:
            actions = json.load(stream)
        for side, mu, split, duration in group:
            yield (
                split,
                sha,
                records(
                    data,
                    actions,
                    side,
                    duration,
                    mu,
                    with_motion=with_motion,
                    worker_orders=worker_orders,
                    spawn_only=spawn_only,
                    with_support=with_support,
                ),
            )
    if out is None:
        return
    ladder = {
        r["replay"]: r
        for r in json.loads((root / "pro-advisor/ladder.json").read_bytes())
    }
    for mid, row in sorted(ladder.items()):
        path = out / "cache" / f"{mid}.gz"
        if not path.exists():
            continue
        with gzip.open(path) as stream:
            data = json.load(stream)
        yield (
            "ladder",
            str(mid),
            records(
                data,
                data["actions"],
                row["side"],
                data["end"],
                row["mu"],
                spawn_only=spawn_only,
            ),
        )


def observed_positions(frames, units, side):
    """Keep the pro sampling clock but include idle and noncombat units in drills."""
    for frame in frames:
        tick = frame["tick"]
        if not tick or tick % 240:
            continue
        for tag, enemy, _, x, y, hp, *_ in frame["units"]:
            key = tag & 0xFFFFFFFF
            u = units.get(key)
            if not u or hp <= 0 or u[0] != (3 - side if enemy else side):
                continue
            if u[1] <= tick and (u[5] is None or tick < u[5]):
                yield tick, key, x, y


def drill_inputs(path, run, *, observed):
    """Local debug replay commands are missing. Join the actual study log by full tag."""
    m = run
    with _streams(path.with_suffix(".SC2Replay")) as (archive, _, proto):
        data = extract(
            proto.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            ),
            (),
        )
    side = m["player_id"]
    if observed:
        data["positions"] = list(
            observed_positions(m["study"]["frames"], data["units"], side)
        )
        # The trace reflects the current form after any same-loop morph.
        data.pop("position_forms", None)
    actions = []
    for f in m["study"]["frames"]:
        for c in f["commands"]:
            if c.get("code") != 1:
                continue
            target = c.get("target")
            kind = {
                16: "move",
                18: "hold",
                23: "target" if target else "attack",
                3674: "target" if target else "attack",
            }.get(c["ability"])
            if kind:
                actions.append(
                    (
                        f["tick"],
                        side,
                        [i & 0xFFFFFFFF for i in c["tags"]],
                        kind,
                        target & 0xFFFFFFFF if target else None,
                        c.get("point"),
                    )
                )
    return data, actions


def drill(
    path,
    *,
    with_motion=False,
    run=None,
    observed=False,
    spawn_only=False,
    with_support=False,
    with_history=False,
):
    m = run if run is not None else json.loads(path.read_bytes())
    data, actions = drill_inputs(path, m, observed=observed)
    return records(
        data,
        actions,
        m["player_id"],
        m["end_tick"],
        m["race"][0] + "v" + m["opponent"][0],
        with_motion=with_motion,
        spawn_only=spawn_only,
        with_support=with_support,
        with_history=with_history,
    )


def features(task, mu, unit, phase, previous, goal, nearby, y):
    # Order type is known only for the conditional destination tasks.
    common = (mu, phase)
    if task in ("destination", "target_zone"):
        common += (y["order"],)
    if task == "order":
        # Back off fine locations to a territory when learning repeated orders.
        return common, (mu, unit, y["location"].split()[0], previous, nearby)
    if task in ("arrival", "destination", "movement"):
        return common, (mu, unit, y["location"], previous, goal, *common[2:])
    return common, common + (unit,) + (() if task == "location" else (y["location"],))


def probabilities(ref, base):
    """Shrink the conditional counts toward ten observations from the prior."""
    return {
        k: (ref[k] + 10 * base[k] / base.total()) / (ref.total() + 10)
        for k in ref.keys() | base.keys()
    }


def evaluate(jobs, accounts=None):
    """Compare conditional distributions with a matchup and time baseline."""
    counts = defaultdict(Counter)
    support = defaultdict(set)
    actual = defaultdict(Counter)
    seen = defaultdict(set)
    stats = defaultdict(Counter)
    proposals = {}
    profile = defaultdict(Counter)
    testing = False
    attempts = defaultdict(set)
    for split, key, rows in jobs:
        if split != "train":
            testing = True
            if key in attempts["train"]:
                raise ValueError("Replay overlaps training")
        elif testing:
            raise ValueError("Finish training before evaluation")
        attempts[split].add(key)
        for mu, unit, phase, tick, side, tag, at, previous, goal, nearby, y in rows:
            seen[split].add(key)
            for task, label in y.items():
                coarse, fine = features(
                    task, mu, unit, phase, previous, goal, nearby, y
                )
                actual[split, task][label] += 1
                if split == "train":
                    for featureset in (coarse, fine):
                        counts[task, featureset][label] += 1
                        support[task, featureset].add(key)
                    continue
                base = counts.get((task, coarse))
                ref = counts.get((task, fine))
                if not base or not ref:
                    continue
                bucket = stats[split, task]
                n = len(support[task, fine])
                if n < 5:
                    continue
                probs = probabilities(ref, base)
                choice = max(probs, key=lambda k: (probs[k], k))
                p = probs[choice]
                bucket["scored"] += 1
                bucket["baseline"] += label == base.most_common(1)[0][0]
                bucket["correct"] += label == choice
                if task == "order":
                    for group in (
                        mu,
                        "all",
                        "nearby" if nearby else "no sampled opponent nearby",
                        unit,
                        mu + " " + unit,
                        *((accounts or {}).get(key, ())),
                    ):
                        totals = profile[split, group]
                        totals["sampled"] += 1
                        totals[label] += 1
                        totals["expected_targets"] += probs.get("target", 0)
                if task in ("arrival", "destination", "target_zone"):
                    bucket["same_zone"] += label == y["location"]
                if (
                    split in ("ladder", "drill")
                    and n >= 12
                    and p >= 0.7
                    and label != choice
                ):
                    k = split, key, tick, unit, y["location"], task
                    if k not in proposals:
                        proposals[k] = {
                            "sample": split,
                            "game": key,
                            "tick": tick,
                            "side": side,
                            "tag": tag,
                            "unit": unit,
                            "matchup": mu,
                            "task": task,
                            "observed": label,
                            "test": choice,
                            "games": n,
                            "estimate": round(p, 3),
                            "events": y,
                            "prior_order": previous,
                            "prior_zone": goal,
                            "nearby": nearby,
                            "order_tick": at,
                        }

    def useful(task):
        val = stats["validation", task]
        return val["scored"] >= 100 and val["correct"] > max(
            val["baseline"], val["same_zone"]
        )

    trials = [v for v in proposals.values() if useful(v["task"])]
    return (
        {
            "order_mix": {
                s: {m: v for (a, m), v in profile.items() if a == s} for s in seen
            },
            "attempted": {s: len(v) for s, v in attempts.items()},
            "games": {s: len(ids) for s, ids in seen.items()},
            "scores": {
                s: {
                    task: {
                        **stats[s, task],
                        "observations": hist.total(),
                        "counts": hist,
                    }
                    for (group, task), hist in actual.items()
                    if group == s
                }
                for s in seen
            },
            "suggestions": Counter(r["sample"] for r in trials),
        },
        trials,
        [[task, k, v, len(support[task, k])] for (task, k), v in counts.items()],
    )


def breakdown(summary):
    lines = [
        "# Unit orders and movement by location",
        "",
        "The first table counts unit samples with a known move, point attack, unit target, hold or Blink in the next 90 loops. Each unit contributes its first such order per sample. A group order can count for multiple units. Direct targeting includes smart commands on an enemy. Orders can fail and a target command does not prove damage.",
        "",
        "The pro estimate conditions on matchup, unit, territory, prior order and whether the tracker sampled an opponent within 12 tiles. It uses at least five training games and shrinks sparse estimates toward the matchup and time prior. Player vision, exact army strengths and patches can differ. A high rate is a reason to review the order sequence.",
        "",
        "| Ladder group | Unit samples | Direct targets | Observed | Pro estimate | Move | Point attack |",
        "|---|---:|---:|---:|---:|---:|---:|",
    ]
    for group, v in sorted(
        summary["order_mix"].get("ladder", {}).items(),
        key=lambda pair: -pair[1]["sampled"],
    ):
        n = v["sampled"]
        lines.append(
            f"| {group} | {n} | {v.get('target', 0)} | {v.get('target', 0) / n:.1%} | {v['expected_targets'] / n:.1%} | {v.get('move', 0)} | {v.get('attack', 0)} |"
        )
    lines.extend(
        [
            "",
            "## Prediction checks",
            "",
            "A base number denotes a distinct town hall site in order of first construction, including failed expansions. Rebuilds within five tiles keep the number. The labels describe historical sites. They do not track flying halls. Within 12 tiles the nearest base takes precedence. Elsewhere the home-to-enemy axis defines thirds and a central strip extending 12% of start separation to either side. Left and right follow the player's perspective. These lanes describe geometry and can cross cliffs.",
            "",
            "Movement uses the same tag and form 240 loops later. Locations use sites known at the initial tick. Command destinations and sampled target locations are distinct. Missing samples are unscored. The comparison uses matchup and time, plus order type for destinations and target locations. The last column assumes the same area. A prediction matching the bot measures agreement, not quality.",
            "",
            "| Set | Prediction | Scored / available | Model | Comparison | Same area |",
            "|---|---|---:|---:|---:|---:|",
        ]
    )
    for split in ("validation", "ladder", "drill"):
        for task, v in summary["scores"].get(split, {}).items():
            n = v.get("scored", 0)

            def rate(key, v=v, n=n):
                return f"{v[key] / n:.1%}" if n and key in v else "n/a"

            lines.append(
                f"| {split} | {task} | {n} / {v['observations']} | {rate('correct')} | {rate('baseline')} | {rate('same_zone')} |"
            )
    return "\n".join(lines) + "\n"


def main():
    import argparse
    from itertools import chain

    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("runtime", type=Path)
    p.add_argument("out", type=Path)
    p.add_argument("--refresh", type=Path)
    p.add_argument("--drills", type=Path, nargs="*", default=[])
    args = p.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    if args.refresh:
        ingest(
            args.runtime / "pro-advisor/ladder.json", args.refresh, args.out / "cache"
        )
    drills = (("drill", str(path), drill(path)) for path in args.drills)
    accounts = {}
    for r in json.loads((args.runtime / "pro-advisor/ladder.json").read_bytes()):
        accounts[str(r["replay"])] = (
            r["bot"],
            r["profile"],
            *(["latest " + r["profile"]] if r["current"] else []),
        )
    report, trials, weights = evaluate(
        chain(read_jobs(args.runtime, args.out), drills), accounts
    )
    save(args.out / "report.md", breakdown(report))
    for name, thing in [
        ("evaluation", report),
        ("advice", trials),
        ("weights", weights),
    ]:
        save(args.out / (name + ".json"), json.dumps(thing))
    print(report["games"], report["suggestions"])


if __name__ == "__main__":
    main()
