"""Simultaneous completed rosters from chronological SC2 melee tracker events.

Counts durable standard melee objects, using the tracker's current controlling
player. Unknown types, hallucinations flagged by the replay, temporary summons
and morph intermediates are excluded. Research upgrades do not add objects.
Permanent production morphs and addon attachments remain distinct. A completed
lifted building still counts as an asset, even though it cannot train.
"""

from collections import Counter
from dataclasses import dataclass, replace
from itertools import groupby
from math import dist

from clips import WORKERS, hallucinated
from loss_sources import BUILDINGS, UNITS
from play_review import clean

PLAYERS = (1, 2)
BASES = {
    "CommandCenter",
    "OrbitalCommand",
    "PlanetaryFortress",
    "Nexus",
    "Hatchery",
    "Lair",
    "Hive",
}
PRODUCTION = {
    "Barracks",
    "Factory",
    "Starport",
    "Gateway",
    "WarpGate",
    "RoboticsFacility",
    "Stargate",
    "BarracksReactor",
    "FactoryReactor",
    "StarportReactor",
    "Reactor",
    "BarracksTechLab",
    "FactoryTechLab",
    "StarportTechLab",
    "TechLab",
}
MODES = {
    "AssimilatorRich": "Assimilator",
    "RefineryRich": "Refinery",
    "ExtractorRich": "Extractor",
    "SupplyDepotLowered": "SupplyDepot",
    "HellionTank": "Hellion",
    "LiberatorAG": "Liberator",
    "ObserverSiegeMode": "Observer",
    "OverseerSiegeMode": "Overseer",
    "SiegeTankSieged": "SiegeTank",
    "SwarmHostBurrowedMP": "SwarmHostMP",
    "ThorAP": "Thor",
    "VikingAssault": "VikingFighter",
    "WarpPrismPhasing": "WarpPrism",
}


def canonical(name):
    """Normalize movement and combat modes while keeping actual morphs."""
    name = MODES.get(name, name)
    for suffix in ("Flying", "Burrowed", "Uprooted"):
        if name.endswith(suffix):
            return name.removesuffix(suffix)
    return name


UNIT_NAMES = {canonical(name) for name in UNITS if name != "Interceptor"} | {
    "MothershipCore"
}
BUILDING_NAMES = {canonical(name) for name in BUILDINGS}
DRONE_FOUNDATIONS = {
    "Hatchery",
    "Extractor",
    "SpawningPool",
    "EvolutionChamber",
    "RoachWarren",
    "BanelingNest",
    "HydraliskDen",
    "LurkerDenMP",
    "InfestationPit",
    "Spire",
    "NydusNetwork",
    "UltraliskCavern",
    "SpineCrawler",
    "SporeCrawler",
}


def category(name):
    """Return the category of a known roster type, or None for excluded types."""
    name = canonical(name)
    if name in WORKERS:
        return "workers"
    if name in BASES:
        return "bases"
    if name in PRODUCTION:
        return "production"
    if name in UNIT_NAMES:
        return "units"
    if name in BUILDING_NAMES:
        return "infrastructure"
    return None


@dataclass(frozen=True)
class Entity:
    generation: int
    owner: int
    name: str
    complete: bool
    illusion: bool

    def counted(self):
        if (
            self.owner in PLAYERS
            and self.complete
            and not self.illusion
            and category(self.name)
        ):
            return self.owner, self.name
        return None


@dataclass
class DroneFoundation:
    owner: int
    point: tuple[float, float]
    completed: int | None = None


def consumed_drone(foundations, event, owner, tick):
    """Find an uncredited Drone retirement at a newly completed structure."""
    if (
        event.get("m_killerPlayerId")
        or event.get("m_x") is None
        or event.get("m_y") is None
    ):
        return None
    point = event["m_x"], event["m_y"]
    matches = []
    for key, building in foundations.items():
        if (
            building.owner != owner
            or building.completed is None
            or not 0 <= tick - building.completed <= 1
        ):
            continue
        # The Drone can retire near the edge of a geyser footprint.
        distance = dist(point, building.point)
        if distance <= 3:
            matches.append((distance, key))
    return min(matches)[1] if matches else None


def rosters(events, through):
    """Return per-player snapshots at loop 0, every change and the inclusive cutoff.

    Events in the same loop are applied together. Init and Done distinguish
    incomplete foundations and warp-ins. Tracker type changes register
    completed morphs or a temporary form, never an invented completion. A
    recycled index replaces its prior generation, and stale updates are ignored.
    When a Zerg foundation and its Drone use separate tags, the tracker can
    keep the Drone until completion. Deduct that builder at construction start,
    and reconcile the retirement from an uncredited Drone death near completion.
    A missing retirement cue leaves the deduction in place.
    """
    entities = {}
    foundations = {}
    committed = Counter()
    counts = {side: Counter() for side in PLAYERS}
    snapshots = {side: [(0, Counter())] for side in PLAYERS}
    for tick, group in groupby(events, key=lambda e: e["_gameloop"]):
        if tick > through:
            break
        changed = set()
        for event in group:
            index = event.get("m_unitTagIndex")
            generation = event.get("m_unitTagRecycle")
            if index is None or generation is None:
                continue
            kind = event["_event"].rsplit(".", 1)[-1]
            old = entities.get(index)
            key = index, generation
            if kind in {"SUnitBornEvent", "SUnitInitEvent"}:
                new = Entity(
                    generation,
                    event["m_controlPlayerId"],
                    canonical(clean(event["m_unitTypeName"])),
                    kind == "SUnitBornEvent",
                    hallucinated(event)
                    or bool(old and old.generation == generation and old.illusion),
                )
                if (
                    kind == "SUnitInitEvent"
                    and new.owner in PLAYERS
                    and new.name in DRONE_FOUNDATIONS
                    and (old is None or old.name != "Drone" or old.owner != new.owner)
                    and key not in foundations
                    and event.get("m_x") is not None
                    and event.get("m_y") is not None
                ):
                    foundations[key] = DroneFoundation(
                        new.owner, (event["m_x"], event["m_y"])
                    )
                    committed[new.owner] += 1
                    changed.add(new.owner)
            elif old is None or old.generation != generation:
                continue
            elif kind == "SUnitDoneEvent":
                new = replace(old, complete=True)
                if key in foundations:
                    foundations[key].completed = tick
            elif kind == "SUnitDiedEvent":
                new = None
                builder = None
                if old.name == "Drone":
                    builder = consumed_drone(foundations, event, old.owner, tick)
                elif key in foundations and foundations[key].completed is None:
                    builder = key
                if builder is not None:
                    owner = foundations.pop(builder).owner
                    committed[owner] -= 1
                    changed.add(owner)
            elif kind == "SUnitTypeChangeEvent":
                name = canonical(clean(event["m_unitTypeName"]))
                new = replace(old, name=name)
            elif kind == "SUnitOwnerChangeEvent":
                new = replace(old, owner=event["m_controlPlayerId"])
            else:
                continue
            if new is None:
                del entities[index]
            else:
                entities[index] = new
            before = old.counted() if old else None
            after = new.counted() if new else None
            if before == after:
                continue
            if before:
                side, name = before
                counts[side][name] -= 1
                if not counts[side][name]:
                    del counts[side][name]
                changed.add(side)
            if after:
                side, name = after
                counts[side][name] += 1
                changed.add(side)
        for side in changed:
            prior = snapshots[side][-1][1]
            current = counts[side] - Counter(Drone=committed[side])
            if prior != current:
                update = tick, current
                if tick == 0:
                    snapshots[side][0] = update
                else:
                    snapshots[side].append(update)

    for side in PLAYERS:
        if snapshots[side][-1][0] < through:
            snapshots[side].append(
                (through, counts[side] - Counter(Drone=committed[side]))
            )
    return snapshots
