"""Find the deployed armies in replay tracker data before rendering a drill."""

import math
from statistics import median

# Setup may remove buildings, producing Broodlings far away before the drill.
# Ignore temporary units for framing, not for combat scoring or replay playback.
_IGNORE = frozenset(
    {
        "Broodling",
        "BroodlingEscort",
        "AdeptPhaseShift",
        "KD8Charge",
        "InvisibleTargetDummy",
        "Larva",
        "Interceptor",
        "DisruptorPhased",
        "Overlord",
        "CommandCenter",
        "Nexus",
        "Hatchery",
    }
)


def opening(events, start):
    """Collect surviving units through the first SC2 observation after setup."""
    active = {}
    for event in events:
        tick = event["_gameloop"]
        if tick > start + 4:
            break
        if not tick or "m_unitTagIndex" not in event:
            continue
        tag = (event["m_unitTagIndex"], event["m_unitTagRecycle"])
        kind = event["_event"].split(".")[-1]
        if kind in ("SUnitBornEvent", "SUnitInitEvent") and event[
            "m_controlPlayerId"
        ] in (1, 2):
            active[tag] = [
                tick,
                event["m_controlPlayerId"],
                event["m_unitTypeName"].decode(),
                event["m_x"],
                event["m_y"],
                None,
            ]
        elif kind == "SUnitDiedEvent" and tick <= start:
            active.pop(tag, None)
        elif kind == "SUnitTypeChangeEvent" and tag in active and tick <= start:
            active[tag][2] = event["m_unitTypeName"].decode()
    return list(active.values())


def refocus(row, units):
    """Move only a displaced, single-site camera with a compact two-sided start."""
    if row.get("fronts") or row.get("category") == "non-combat" or row.get("format"):
        return None
    start = max(24, row["start"])
    teams = [[], []]
    for tick, side, kind, x, y, dead, *_ in units:
        if (
            0 < tick <= start + 4
            and (dead is None or dead > start)
            and kind not in _IGNORE
            and not kind.startswith("Beacon")
        ):
            teams[side - 1].append((x, y))
    if not all(teams):
        return None
    # Give each side equal weight. One army can outnumber the other ten to one.
    target = [sum(median(p[d] for p in team) for team in teams) / 2 for d in (0, 1)]
    origin = row["center"]
    points = teams[0] + teams[1]
    if (
        math.dist(origin, target) >= 12
        and min(math.dist(origin, p) for p in points) >= 8
        and max(math.dist(target, p) for p in points) <= 15
    ):
        return target
    return None
