"""Measure command spacing in likely stutter steps. Replay orders cannot time shots.

This is a kill-conditioned diagnostic. Do not train cooldowns or estimate the
frequency of kiting from it. The tracker only credits one unit for each kill.
"""

import argparse
import hashlib
import json
import sqlite3
import sys
from collections import defaultdict, deque
from concurrent.futures import ProcessPoolExecutor
from contextlib import closing
from pathlib import Path
from statistics import quantiles

from clips import ReplayCueError, _streams, hallucinated

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from replay_commands import COMMAND, expand_commands, record_player

# Empirical candidate for point/unit Attack in the sampled packs. Preserve
# explicit enemy-target evidence so it can be audited separately.
LINKS = {
    91115: 46,
    92028: 46,
    92138: 46,
    92174: 46,
    92440: 46,
    93272: 46,
    93333: 46,
    94137: 46,
    95841: 46,
}
# About two seconds per cycle and one second of adjacent kill evidence at Faster.
CYCLE = 45
MARGIN = 22

# A reporting cohort, never a runtime unit-policy table. Keep other forms
# in the output so a reviewer can inspect deployment, melee and casting.
RANGED_SAMPLE = frozenset(
    [
        "Marine",
        "Marauder",
        "Reaper",
        "Ghost",
        "Hellion",
        "SiegeTank",
        "Banshee",
        "VikingFighter",
        "VikingAssault",
        "HellionTank",
        "Stalker",
        "Immortal",
        "Adept",
        "Archon",
        "Queen",
        "Hydralisk",
        "Roach",
        "Mutalisk",
        "Tempest",
        "Ravager",
        "Corruptor",
        "Sentry",
        "Colossus",
    ]
)


def mask_indices(length, bits, alignment):
    """Undo s2protocol packing across SC2's 32-bit selection mask words.

    The replay serializer writes words separately. s2protocol reads one
    bitarray, so each byte straddling a word boundary joins two fragments
    in the opposite order. In these builds the user/event header occupies
    5+7 bits after whole bytes of loop delta. The slot adds 4 bits, then
    subgroup (9) or group operation (3), mask choice (2), and length (9).
    This leaves an offset of 4 for a selection delta and 6 for a hotkey.
    """
    for boundary in range(32, length, 32):
        tail = min(8 - alignment, length - boundary)
        shift = length - boundary - tail
        mask = (1 << (alignment + tail)) - 1
        byte = (bits >> shift) & mask
        joined = (byte >> alignment) | ((byte << tail) & mask)
        bits ^= (byte ^ joined) << shift
    for offset in range(0, length, 8):
        width = min(8, length - offset)
        chunk = bits >> (length - offset - width)
        for i in range(width):
            if chunk & (1 << i):
                yield offset + i


def cleared(members, mask, *, alignment=4):
    """Apply SC2's removal mask to the selection in ascending full-tag order.

    Wire additions are grouped by unit type, not removal index. In a packed
    mask, s2protocol returns a big-endian sequence of chunks. Within each
    full byte (and the final short chunk), bit zero is the first portrait.
    The game omits trailing zero bits, so untouched members must survive.
    """
    if mask == {"ZeroIndices": []}:
        return set()
    if members is None:
        return None
    if mask == {"None": None}:
        return members
    if len(mask) != 1:
        return None
    kind, value = next(iter(mask.items()))
    if kind == "Mask":
        if (
            not isinstance(value, (tuple, list))
            or len(value) != 2
            or not all(type(x) is int for x in value)
        ):
            return None
        length, bits = value
        if not 0 <= length <= len(members) or not 0 <= bits < 1 << length:
            return None
        if not bits:
            return members
        if length == len(members) and bits == (1 << length) - 1:
            return set()
        removed = set(mask_indices(length, bits, alignment))
        return {tag for i, tag in enumerate(sorted(members)) if i not in removed}
    if kind in ("ZeroIndices", "OneIndices"):
        if not isinstance(value, (tuple, list)) or any(
            type(x) is not int for x in value
        ):
            return None
        positions = set(value)
        if len(positions) != len(value) or any(
            i < 0 or i >= len(members) for i in positions
        ):
            return None
        return {
            tag
            for i, tag in enumerate(sorted(members))
            if (i in positions) == (kind == "ZeroIndices")
        }
    return None


def change(groups, event, *, explicit_steals=False):
    if "m_delta" in event:
        i = event["m_controlGroupId"]
        delta = event["m_delta"]
        old = cleared(groups[i], delta["m_removeMask"])
        groups[i] = old | set(delta["m_addUnitTags"]) if old is not None else None
        return
    i, op = event["m_controlGroupIndex"], event["m_controlGroupUpdate"]
    cur = groups[10]
    if op == 2:
        groups[10] = cleared(groups[i], event["m_mask"], alignment=6)
    elif op in (0, 1, 4, 5):
        old = (
            cleared(groups[i], event["m_mask"], alignment=6) if op in (1, 5) else set()
        )
        groups[i] = old | cur if cur is not None and old is not None else None
        if op in (4, 5) and not explicit_steals:
            for other in range(10):
                if other != i and groups[other] is not None:
                    groups[other] = groups[other] - cur if cur is not None else None
    elif op == 3:
        groups[i] = set()
    else:
        groups[i] = groups[10] = None


def order(event, side, link):
    data = event["m_data"]
    point = data.get("TargetPoint")
    target = data.get("TargetUnit") or {}
    enemy = target.get("m_snapshotControlPlayerId") == 3 - side
    ability = event.get("m_abil")
    if not ability:
        return ("attack", True) if enemy else ("move" if point else None, False)
    if (ability["m_abilLink"], ability["m_abilCmdIndex"]) == (link, 0) and (
        enemy or point
    ):
        return "attack", enemy
    return None, False


def tracker_events(events, unit_tag):
    """Use owner at the instant of death. Ignore neutral and friendly fire."""
    owners = {}
    kills = defaultdict(list)
    users = {}
    for event in events:
        kind = event["_event"].split(".")[-1]
        if kind == "SPlayerSetupEvent":
            record_player(users, event)
        if "m_unitTagIndex" not in event:
            continue
        tag = unit_tag(event["m_unitTagIndex"], event["m_unitTagRecycle"])
        if kind in ("SUnitBornEvent", "SUnitInitEvent", "SUnitOwnerChangeEvent"):
            owners[tag] = event["m_controlPlayerId"]
        elif kind == "SUnitDiedEvent":
            side = event.get("m_killerPlayerId")
            owner = owners.pop(tag, None)
            if (
                side in (1, 2)
                and owner == 3 - side
                and event.get("m_killerUnitTagIndex") is not None
                and event.get("m_killerUnitTagRecycle") is not None
            ):
                killer = unit_tag(
                    event["m_killerUnitTagIndex"], event["m_killerUnitTagRecycle"]
                )
                kills[side, killer].append(event["_gameloop"])
    return users, kills


def cycles(events, commands, unit_tag, build):
    users, kills = tracker_events(events, unit_tag)
    if len(users) != 2 or set(users.values()) != {1, 2}:
        raise ReplayCueError("Missing player mapping")
    selections = {uid: [set() for _ in range(11)] for uid in users}
    history = {uid: deque(maxlen=5) for uid in users}
    live = {}
    illusions = set()
    pos = 0
    for event in expand_commands(commands):
        uid = (event.get("_userid") or {}).get("m_userId")
        if uid not in users:
            continue
        tick = event["_gameloop"]
        while pos < len(events) and events[pos]["_gameloop"] <= tick:
            e = events[pos]
            pos += 1
            if "m_unitTagIndex" not in e:
                continue
            k = e["_event"].split(".")[-1]
            tag = unit_tag(e["m_unitTagIndex"], e["m_unitTagRecycle"])
            if k == "SUnitDiedEvent":
                live.pop(tag, None)
            elif k in (
                "SUnitBornEvent",
                "SUnitInitEvent",
                "SUnitOwnerChangeEvent",
                "SUnitTypeChangeEvent",
            ):
                owner, unit = live.get(tag, (None, None))
                name = e.get("m_unitTypeName", unit)
                live[tag] = (
                    e.get("m_controlPlayerId", owner),
                    name.decode() if isinstance(name, bytes) else name,
                )
                if k == "SUnitBornEvent" and hallucinated(e):
                    illusions.add(tag)
        groups = selections[uid]
        h = history[uid]
        side = users[uid]
        if event["_event"].endswith(
            (".SSelectionDeltaEvent", ".SControlGroupUpdateEvent")
        ):
            change(groups, event)
            h.clear()
            continue
        if event["_event"] != COMMAND:
            if event["_event"].endswith(".SCommandManagerResetEvent"):
                h.clear()
            continue
        action, enemy = order(event, side, LINKS[build])
        if not action or not groups[10]:
            h.clear()
            continue
        # The last Attack before a change of direction, then the entire
        # movement burst up to the next Attack. Do not count spam twice.
        if h and h[-1][0] == action:
            if action == "attack":
                h[-1] = (action, tick, enemy)
            continue
        h.append((action, tick, enemy))
        if len(h) < 3 or action != "attack":
            continue
        start, move = h[-3], h[-2]
        if not start[1] < move[1] < tick <= start[1] + CYCLE:
            continue
        actors = {
            tag: live[tag][1]
            for tag in groups[10]
            if tag in live and live[tag][0] == side and tag not in illusions
        }
        credited = sorted(
            {
                kind
                for tag, kind in actors.items()
                if kind
                and any(
                    start[1] - MARGIN <= t <= tick + MARGIN
                    for t in kills.get((side, tag), ())
                )
            }
        )
        if credited:
            yield {
                "side": side,
                "attack": start[1],
                "move": move[1],
                "next": tick,
                "types": credited,
                "selected": len(actors),
                "enemy_target": start[2] or enemy,
                "repeat": len(h) == 5
                and h[0][1] < h[1][1] < h[2][1] <= h[0][1] + CYCLE,
            }


def analyze(item):
    sha, year, path = item
    if not path:
        return [], "missing"
    if hashlib.sha256(path.read_bytes()).hexdigest() != sha:
        return [], "changed"
    try:
        with _streams(path) as (archive, header, protocol):
            build = header["m_version"]["m_baseBuild"]
            if build not in LINKS:
                return [], f"unmapped build {build}"
            tracker = list(
                protocol.decode_replay_tracker_events(
                    archive.read_file("replay.tracker.events")
                )
            )
            commands = protocol.decode_replay_game_events(
                archive.read_file("replay.game.events")
            )
            return [
                dict(row, sha=sha, year=year, build=build)
                for row in cycles(tracker, commands, protocol.unit_tag, build)
            ], None
    except ReplayCueError as error:
        return [], str(error)


def inventory(root):
    archive = json.loads((root / "players.json").read_text())
    years = {row["key"][3:]: row["year"] for row in archive["rows"]}
    paths = {}
    with closing(
        sqlite3.connect(f"file:{root / 'archive.sqlite'}?mode=ro", uri=True)
    ) as db:
        for sha, name in db.execute("SELECT sha,path FROM files ORDER BY length(path)"):
            if sha in years and sha not in paths and Path(name).is_file():
                paths[sha] = Path(name)
    return [
        (sha, year, paths.get(sha))
        for sha, year in years.items()
        if sha not in archive["excluded"]
    ]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--workers", type=int, default=4)
    args = parser.parse_args()
    items = inventory(args.root)
    results = defaultdict(list)
    with ProcessPoolExecutor(args.workers) as pool, args.output.open("w") as stream:
        for item, (rows, error) in zip(items, pool.map(analyze, items), strict=True):
            if error:
                print("Skipped", item[0], error, file=sys.stderr)
            for row in rows:
                print(json.dumps(row), file=stream)
                if RANGED_SAMPLE.issuperset(row["types"]):
                    results[row["year"], row["build"]].append(row)
    for key, rows in sorted(results.items()):
        delays = [r["next"] - r["move"] for r in rows]
        print(
            *key,
            len({r["sha"] for r in rows}),
            "games",
            len(rows),
            "sequences",
            quantiles(delays, n=4) if len(delays) > 1 else delays,
            "loops from movement back to attack",
        )
