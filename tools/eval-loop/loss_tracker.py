"""Shared tracker accounting for production and professional games."""

import math

from clips import hallucinated

HALLS = {
    "CommandCenter",
    "Hatchery",
    "Nexus",
    "OrbitalCommand",
    "PlanetaryFortress",
    "Lair",
    "Hive",
}


def tracker(events, us):
    """Preserve subsecond timing and killer identities, even after a detonation."""
    them = 3 - us
    stats, halls = {1: [], 2: []}, {1: {}, 2: {}}
    units, births, deaths = {}, [], []
    illusions = set()
    sec = 0
    for e in events:
        kind = e["_event"].split(".")[-1]
        # 112 loops per five seconds. Exact boundaries must remain integral.
        sec = e["_gameloop"] * 5 / 112
        if kind == "SPlayerStatsEvent":

            def value(key, scores=e["m_stats"]):
                return scores["m_scoreValue" + key]

            def resources(field):
                return value("Minerals" + field) + value("Vespene" + field)

            def committed(category):
                return sum(
                    resources(prefix + category)
                    for prefix in ("UsedCurrent", "UsedInProgress", "Lost")
                )

            stats[e["m_playerId"]].append(
                [
                    sec,
                    value("WorkersActiveCount"),
                    resources("UsedActiveForces"),
                    value("MineralsCurrent"),
                    value("VespeneCurrent"),
                    round(value("FoodUsed") / 4096, 1),
                    int(value("FoodMade") / 4096),
                    resources("KilledArmy"),
                    {
                        "current": resources("UsedCurrentArmy"),
                        "lost": resources("LostArmy"),
                        "training": resources("UsedInProgressArmy"),
                        "rate": resources("CollectionRate"),
                        "economy": committed("Economy"),
                        "technology": committed("Technology"),
                    },
                ]
            )
        if "m_unitTagIndex" not in e:
            continue
        tag = e["m_unitTagIndex"], e["m_unitTagRecycle"]
        if kind == "SUnitBornEvent" and hallucinated(e):
            illusions.add(tag)
        if tag in illusions:
            continue
        if kind in ("SUnitBornEvent", "SUnitInitEvent", "SUnitTypeChangeEvent"):
            player = e.get("m_controlPlayerId", units.get(tag, (None,))[0])
            unit = e["m_unitTypeName"].decode()
            units[tag] = player, unit
            if player in halls:
                if unit in HALLS and "m_x" in e:
                    halls[player][tag] = e["m_x"], e["m_y"]
                if e["_gameloop"] > 0:
                    births.append(
                        [sec, player == us, unit, tag[0], e.get("m_x"), e.get("m_y")]
                    )
        elif kind == "SUnitOwnerChangeEvent" and tag in units:
            # Disguises and temporary control can change the player credited
            # at death without creating another unit.
            previous, unit = units[tag]
            owner = e["m_controlPlayerId"]
            units[tag] = owner, unit
            position = halls.get(previous, {}).pop(tag, None)
            if position and owner in halls:
                halls[owner][tag] = position
        elif kind == "SUnitDiedEvent" and tag in units:
            player, unit = units[tag]
            if player not in halls:
                continue
            halls[player].pop(tag, None)
            if e.get("m_killerPlayerId") != 3 - player:
                continue
            killer = units.get(
                (e.get("m_killerUnitTagIndex"), e.get("m_killerUnitTagRecycle")),
                (0, "?"),
            )[1]
            xy = e["m_x"], e["m_y"]
            distances = [
                round(
                    min(
                        (math.dist(xy, base) for base in halls[p].values()), default=999
                    )
                )
                for p in (us, them)
            ]
            deaths.append([sec, player == us, unit, killer, *xy, *distances, tag[0]])
    if not stats[us] or not stats[them]:
        raise ValueError("Missing tracker stats")
    return {
        "sec": math.ceil(sec),
        "deaths": deaths,
        "births": births,
        "us": stats[us],
        "them": stats[them],
    }
