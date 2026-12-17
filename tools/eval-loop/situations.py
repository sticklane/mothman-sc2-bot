"""Local encounters, independent of the final game outcome."""

from collections import Counter, defaultdict
from statistics import median

from clips import WORKERS
from play_review import BASE, FLYING_HALLS, FPS, HALLS, peer_priority

WINDOW = 672
RADIUS = 18
SCOUTS = WORKERS | {"Observer", "Overlord", "Overseer", "Changeling"}
GROUND = {
    "Zergling",
    "ZerglingBurrowed",
    "Hellion",
    "Adept",
    "Zealot",
    "Reaper",
    "Baneling",
}
STATIC = {
    "PhotonCannon",
    "SpineCrawler",
    "SporeCrawler",
    "Bunker",
    "MissileTurret",
    "ShieldBattery",
    "PlanetaryFortress",
}


def hall_sites(game):
    """Yield (first loop, exclusive relocation cutoff, original hall at site).

    Only the final grounded site can become a fallen base. Preserve the
    construction loop for main/expansion labels and leave build history intact.
    """
    updates = defaultdict(list)
    for tick, side, name, x, y, idx in game.get("positions", ()):
        if name in FLYING_HALLS:
            updates[side, idx].append((tick, None, None))
        elif name in HALLS:
            updates[side, idx].append((tick, x, y))
    for tick, side, idx, x, y in game.get("hall_moves", ()):
        updates[side, idx].append((tick, x, y))
    for b in game["buildings"]:
        if b[2] not in BASE:
            continue
        first = b[0]
        site = b
        if b[2] == "CommandCenter" and len(b) > 7:
            for tick, x, y in sorted(updates[b[1], b[7]], key=lambda a: a[0]):
                # Tracker indices can be recycled after a building dies.
                if tick < b[0] or (b[6] is not None and tick > b[6]):
                    continue
                if site and (x, y) == (site[3], site[4]):
                    continue
                if site and first < tick:
                    yield first, tick, [*site[:6], None, *site[7:]]
                site = [*b[:3], x, y, *b[5:]] if x is not None else None
                first = tick
        if site:
            yield first, float("inf"), site


def shade_raids(game, side):
    """Group simultaneous shade starts at the same live enemy base.

    Only tracker evidence is used. A shade's last location cannot establish
    whether the Adept transferred or cancelled. Nearby losses are local
    outcomes, since the tracker does not identify each shade's caster.
    """
    sites = [(start, stop, b) for start, stop, b in hall_sites(game) if b[1] == 3 - side]
    bases = [b for _, _, b in sites]

    def distance_sq(b, x, y):
        return (b[3] + 0.5 - x) ** 2 + (b[4] + 0.5 - y) ** 2

    waves = {}
    for tick, owner, x, y, end, ex, ey in game.get("shades", []):
        if owner != side:
            continue
        live = [i for i, (start, stop, b) in enumerate(sites)
                if start <= tick < stop and b[5] is not None and b[5] <= tick
                and (b[6] is None or tick < b[6])]
        idx = min(live, key=lambda i: distance_sq(bases[i], x, y), default=None)
        if idx is None or distance_sq(bases[idx], x, y) > 16**2:
            continue
        base = bases[idx]
        wave = waves.setdefault((tick, idx), {
            "start": tick, "base": base[2], "at": base[3:5], "main": base[0] == 0,
            "shades": 0, "started_near": 0, "ended_near": 0, "unresolved": 0,
            "worker_kills": 0, "adept_losses": 0,
            "window": min(round(10 * FPS), game["end"] - tick),
        })
        wave["shades"] += 1
        wave["started_near"] += int(distance_sq(base, x, y) <= 12**2)
        if end is None or ex is None or ey is None:
            wave["unresolved"] += 1
        elif distance_sq(base, ex, ey) <= 12**2:
            wave["ended_near"] += 1

    if not waves:
        return []
    # A new cast at this site ends the preceding outcome window. Assign
    # each death to at most one site even when mineral lines overlap.
    previous = {}
    for (tick, idx), wave in sorted(waves.items()):
        wave["static"] = sum(
            b[1] == 3 - side and b[2] in STATIC
            and b[5] is not None and b[5] <= tick and (b[6] is None or tick < b[6])
            and distance_sq(bases[idx], b[3], b[4]) <= 16**2
            for b in game["buildings"]
        )
        if idx in previous:
            prior = previous[idx]
            prior["window"] = min(prior["window"], tick - prior["start"])
        previous[idx] = wave
    for tick, pid, name, x, y, attacker, _ in game["kills"]:
        if pid == side and name == "Adept":
            stat = "adept_losses"
        elif pid == 3 - side and name in WORKERS and attacker == "Adept":
            stat = "worker_kills"
        else:
            continue
        nearby = [(distance_sq(bases[i], x, y), -start, i)
                  for (start, i), r in waves.items() if start <= tick < start + r["window"]]
        if nearby:
            d2, neg_start, i = min(nearby)
            if d2 <= 16**2:
                waves[-neg_start, i][stat] += 1
    return [waves[k] for k in sorted(waves)]


def shade_signature(match, raid):
    return (match, raid["main"], raid["shades"], raid["started_near"], raid["static"])


def shade_peers(index, match, build, raid, exclude):
    """Return individual examples, never treating a repeated cast as another game."""
    if raid["window"] != round(10 * FPS):
        return []
    peers = {}
    choices = index.get(shade_signature(match, raid), [])
    for ref, other in sorted(choices, key=lambda x: (
        x[0]["build"] != build, x[0]["year"] == 2024,
        abs(x[1]["start"] - raid["start"]), x[0]["key"]
    )):
        key = ref["key"]
        if key == exclude or key in peers or other["window"] != raid["window"]:
            continue
        if ref["build"] != build and sum(p["build"] == build for p in peers.values()) >= 3:
            break
        peers[key] = {
            "key": key, "side": ref["side"], "year": ref["year"], "build": ref["build"],
            "start": other["start"], "at": other["at"],
            "worker_kills": other["worker_kills"], "adept_losses": other["adept_losses"],
        }
        if len(peers) == 8:
            break
    return list(peers.values())


def unit(name):
    return name.replace("Burrowed", "").replace("Sieged", "").removesuffix("MP")


def encounters(game, *, follow_base_loss=False):
    """Non-overlapping time windows per place. Two bases may fight simultaneously."""
    sites = list(hall_sites(game))
    pockets = []
    active = []
    for event in sorted(game["positions"] + game["kills"], key=lambda e: e[0]):
        t, p, n, x, y, _source = event[:6]
        if p not in (1, 2) or n.startswith("Beacon"):
            continue
        death = len(event) == 7
        nearby = [
            b
            for first, stop, b in sites
            if first <= t < stop
            and (b[6] is None or b[6] >= t)
            and (x - b[3]) ** 2 + (y - b[4]) ** 2 <= RADIUS**2
        ]
        anchor = min(
            nearby, key=lambda b: (x - b[3]) ** 2 + (y - b[4]) ** 2, default=None
        )
        if not death and anchor is None:
            continue
        # A casualty is evidence of a loss, but the attacker may already
        # be gone. Wait through the rest of this tick for simultaneous
        # evidence before starting a full response window at that base.
        active = [
            a
            for a in active
            if t == a["t"] or (not a["loss_only"] and t < a["t"] + WINDOW)
        ]
        scene = next(
            (
                a
                for a in active
                if a["base"] is anchor
                and (x - a["x"]) ** 2 + (y - a["y"]) ** 2 <= RADIUS**2
            ),
            None,
        )
        # A destroyed town hall disappears from nearby on the next tick.
        # Keep subsequent casualties with that defense until its window closes.
        if follow_base_loss and death and anchor is None:
            scene = min(
                (
                    a
                    for a in active
                    if a["base"]
                    and a["base"][6] is not None
                    and a["base"][6] < t
                    and (x - a["x"]) ** 2 + (y - a["y"]) ** 2 <= RADIUS**2
                ),
                key=lambda a: (x - a["x"]) ** 2 + (y - a["y"]) ** 2,
                default=scene,
            )
            if scene is None:
                # A base can fall near the end of a defense window. Attribute
                # the next contact to its former site for at most 30 seconds.
                anchor = min(
                    (
                        b
                        for _, _, b in sites
                        if b[6] is not None
                        and t - WINDOW < b[6] < t
                        and (x - b[3]) ** 2 + (y - b[4]) ** 2 <= RADIUS**2
                    ),
                    key=lambda b: (x - b[3]) ** 2 + (y - b[4]) ** 2,
                    default=None,
                )
        if scene is None:
            if not death and p == anchor[1]:
                continue
            loss_only = bool(anchor and death and p != anchor[1])
            if loss_only and anchor[6] is not None and anchor[6] < t:
                # Positions near a destroyed base have no live anchor and
                # were skipped above. Recover evidence on this tick only.
                loss_only = not any(
                    tick == t
                    and side == p
                    and (px - anchor[3]) ** 2 + (py - anchor[4]) ** 2 <= RADIUS**2
                    for tick, side, _, px, py, _ in game["positions"]
                )
            scene = {
                "t": t,
                "base": anchor,
                "x": anchor[3] if anchor else x,
                "y": anchor[4] if anchor else y,
                "events": [],
                "loss_only": loss_only,
            }
            pockets.append(scene)
            active.append(scene)
        if scene["loss_only"]:
            defender = p == scene["base"][1]
            if (death and defender) or (not death and not defender):
                scene["loss_only"] = False
        scene["events"].append(event)
    return pockets


def describe(game, pockets, side):
    result = []
    foe = 3 - side
    for a in pockets:
        t, x, y, b = a["t"], a["x"], a["y"], a["base"]
        region = (
            "Field"
            if not b
            else ("Home" if b[1] == side else "Away")
            + (" main" if not b[0] else " expansion")
        )
        losses = [0, 0, 0]
        workers = [0, 0, 0]
        structures = [0, 0, 0]
        types = {1: Counter(), 2: Counter()}
        seen = set()
        for e in a["events"]:
            _, pid, name, _, _, src = e[:6]
            if len(e) == 7:
                if name in WORKERS:
                    workers[pid] += 1
                elif e[6]:
                    structures[pid] += 1
                else:
                    losses[pid] += 1
                if not e[6]:
                    types[pid][unit(name)] += 1
                if src:
                    types[3 - pid][unit(src)] += 1
            elif (pid, src) not in seen and name not in (
                "CreepTumor",
                "CreepTumorBurrowed",
            ):
                types[pid][unit(name)] += 1
                seen.add((pid, src))
        attackers = types[3 - b[1]] if b else types[foe]
        if not attackers and not sum(workers + losses + structures):
            continue
        threat = next(
            (n for n, _ in attackers.most_common() if n not in SCOUTS),
            next(iter(attackers), "Unknown"),
        )
        if a.get("loss_only"):
            kind = "Attacker lost"
        elif b and threat in SCOUTS:
            kind = (
                "Scout contact"
                if not sum(workers + losses + structures)
                else "Worker or scout fight"
            )
        elif b and threat in GROUND:
            kind = "Ground incursion"
        elif b:
            kind = "Base pressure"
        else:
            kind = "Field fight"
        defense = sum(
            r[2] in STATIC
            and r[1] == (b[1] if b else side)
            and r[5] is not None
            and r[5] <= t
            and (not r[6] or r[6] > t)
            and (r[3] - x) ** 2 + (r[4] - y) ** 2 <= RADIUS**2
            for r in game["buildings"]
        )
        result.append(
            {
                "t": t,
                "x": x,
                "y": y,
                "kind": kind,
                "area": region,
                "threat": threat,
                "def": defense,
                "ours": list(types[side]),
                "theirs": list(types[foe]),
                "w": workers[side],
                "k": workers[foe],
                "lost": losses[side],
                "took": losses[foe],
                "build": structures[side],
                "baseBuild": game["build"],
                "year": game.get("year"),
                "destroyed": structures[foe],
                "complete": game["end"] >= t + WINDOW,
            }
        )
    return result


def signature(match, a):
    return (match, a["area"].split()[0], a["kind"], a["threat"])


def index_pro(records):
    index = defaultdict(list)
    for r, scenes in records:
        for a in scenes:
            if (
                a["complete"]
                and a["threat"] != "Unknown"
                and a["kind"] != "Attacker lost"
            ):
                index[signature(r["match"], a)].append((r["key"], r["side"], a))
    return index


def similar(index, match, a, exclude=None):
    choices = []
    local = set(a["ours"] + a["theirs"]) - WORKERS
    for key, p, b in index.get(signature(match, a), []):
        if key == exclude:
            continue
        dt = abs(a["t"] - b["t"]) / FPS
        if dt > (
            45
            if min(a["t"], b["t"]) < 240 * FPS
            else 120
            if min(a["t"], b["t"]) < 420 * FPS
            else 300
        ):
            continue
        other = set(b["ours"] + b["theirs"]) - WORKERS
        overlap = len(local & other) / max(1, len(local | other))
        if abs(a["def"] - b["def"]) > 1 or (
            a["area"] == "Field" and not (set(a["ours"]) & set(b["ours"]))
        ):
            continue
        score = (
            dt / 100
            + abs(a["def"] - b["def"]) * 0.4
            - overlap
            + 0.25 * (a["area"] != b["area"])
        )
        cross, penalty = peer_priority(a["baseBuild"], b)
        choices.append(((cross, score + penalty), key, p, b["t"], b))
    best = {}
    for (cross, _), key, p, t, b in sorted(choices, key=lambda v: v[:4]):
        if (
            cross
            and len(best) >= 3
            and all(v[2]["baseBuild"] == a["baseBuild"] for v in best.values())
        ):
            break
        best.setdefault(key, (p, t, b))
        if len(best) == 8:
            break
    return best


def grade(index, match, a, exclude=None):
    if a["kind"] == "Attacker lost":
        return
    peers = similar(index, match, a, exclude)
    if not peers:
        return
    a["peers"] = [
        [
            k,
            p,
            t,
            b["x"],
            b["y"],
            b["w"],
            b["k"],
            b["lost"],
            b["took"],
            b["def"],
            b["area"],
        ]
        for k, (p, t, b) in peers.items()
    ]
    a["crossBuild"] = any(
        b["baseBuild"] != a["baseBuild"] for _, _, b in peers.values()
    )
    if not a["complete"] or len(peers) < 3 or a["kind"] == "Scout contact":
        return
    field = a["area"] == "Field"
    if field and a["crossBuild"]:
        return
    away = a["area"].startswith("Away")

    def measure(row):
        return row["took"] - row["lost"] if field else row["k"] if away else row["w"]

    expected = median(measure(b) for _, _, b in peers.values())
    a["metric"] = (
        "Nonworker kill balance"
        if field
        else "Workers killed"
        if away
        else "Workers lost"
    )
    a["value"] = measure(a)
    a["median"] = expected
    a["gap"] = (expected - measure(a)) if field or away else (measure(a) - expected)
