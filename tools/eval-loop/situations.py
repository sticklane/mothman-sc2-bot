"""Local encounters, independent of the final game outcome."""

from collections import Counter, defaultdict
from statistics import median

from clips import WORKERS
from play_review import BASE, FPS, peer_priority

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


def unit(name):
    return name.replace("Burrowed", "").replace("Sieged", "").removesuffix("MP")


def encounters(game, *, follow_base_loss=False):
    """Non-overlapping time windows per place. Two bases may fight simultaneously."""
    bases = [b for b in game["buildings"] if b[2] in BASE]
    pockets = []
    active = []
    for event in sorted(game["positions"] + game["kills"], key=lambda e: e[0]):
        t, p, n, x, y, _source = event[:6]
        if p not in (1, 2) or n.startswith("Beacon"):
            continue
        death = len(event) == 7
        nearby = [
            b
            for b in bases
            if b[0] <= t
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
                if a["base"] == anchor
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
                        for b in bases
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
