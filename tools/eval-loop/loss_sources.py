"""Attribute enemy last hits once per tracker death, independent of overlapping fights."""

from collections import Counter, defaultdict

from clips import WORKERS
from play_review import FPS

# Standard unit data from Base75689 ResponseData, mineral_cost + vespene_cost.
# These values include the parent of a morph and the Drone used by a Zerg building.
# They estimate replacement value, not net spending, refunds or income denied.
UNITS = {
    name: cost
    for cost, names in {
        15: "Interceptor",
        25: "Zergling ZerglingBurrowed",
        50: "Drone DroneBurrowed Marine Probe SCV",
        75: "Baneling BanelingBurrowed",
        100: "Hellion HellionTank Observer ObserverSiegeMode Overlord OverlordTransport Reaper Roach RoachBurrowed WidowMine WidowMineBurrowed Zealot",
        125: "Adept Marauder",
        150: "Hydralisk HydraliskBurrowed Queen QueenBurrowed Sentry",
        175: "Cyclone Stalker SwarmHostBurrowedMP SwarmHostMP",
        200: "HighTemplar Medivac Mutalisk Overseer OverseerSiegeMode Ravager",
        225: "VikingAssault VikingFighter",
        250: "Banshee Corruptor DarkTemplar Infestor InfestorBurrowed Phoenix Raven WarpPrism WarpPrismPhasing",
        275: "Ghost Liberator LiberatorAG SiegeTank SiegeTankSieged",
        300: "Disruptor LurkerMP LurkerMPBurrowed Oracle Viper",
        375: "Immortal",
        400: "VoidRay",
        425: "Tempest",
        450: "Archon",
        475: "Ultralisk UltraliskBurrowed",
        500: "Colossus Thor ThorAP",
        550: "BroodLord",
        600: "Carrier Mothership",
        700: "Battlecruiser",
    }.items()
    for name in names.split()
}
BUILDINGS = {
    name: cost
    for cost, names in {
        75: "Assimilator AssimilatorRich BarracksTechLab Extractor ExtractorRich FactoryTechLab Refinery RefineryRich StarportTechLab TechLab",
        100: "BarracksReactor Bunker FactoryReactor MissileTurret Pylon Reactor ShieldBattery StarportReactor SupplyDepot SupplyDepotLowered",
        125: "EngineeringBay EvolutionChamber SporeCrawler SporeCrawlerUprooted",
        150: "Barracks BarracksFlying CyberneticsCore Forge Gateway NydusCanal PhotonCannon SpineCrawler SpineCrawlerUprooted WarpGate",
        200: "Armory BanelingNest GhostAcademy RoachWarren",
        225: "SensorTower",
        250: "Factory FactoryFlying HydraliskDen InfestationPit RoboticsFacility SpawningPool Starport StarportFlying TwilightCouncil",
        300: "DarkShrine FusionCore LurkerDenMP RoboticsBay Stargate",
        350: "Hatchery NydusNetwork TemplarArchive",
        400: "CommandCenter CommandCenterFlying Nexus UltraliskCavern",
        450: "Spire",
        500: "FleetBeacon",
        550: "OrbitalCommand OrbitalCommandFlying",
        600: "Lair",
        700: "GreaterSpire PlanetaryFortress",
        950: "Hive",
    }.items()
    for name in names.split()
}

# Do not rank victims that cost only time or energy. Track any unpriced
# victims separately so a new unit cannot silently change the comparison.
FREE = {
    "AutoTurret",
    "Broodling",
    "BroodlingEscort",
    "Changeling",
    "ChangelingMarine",
    "ChangelingMarineShield",
    "ChangelingZealot",
    "ChangelingZergling",
    "ChangelingZerglingWings",
    "CreepTumor",
    "CreepTumorBurrowed",
    "CreepTumorQueen",
    "Larva",
    "LocustMP",
    "LocustMPFlying",
    "MULE",
    "OracleStasisTrap",
    "AdeptPhaseShift",
    "DisruptorPhased",
    "KD8Charge",
}
# Some forms have no price in ResponseData. Use the resulting unit for
# identifiable morphs. A generic Egg does not identify what was training.
MORPHS = {
    "RavagerCocoon": "Ravager",
    "LurkerMPEgg": "LurkerMP",
    "BanelingCocoon": "Baneling",
    "BroodLordCocoon": "BroodLord",
    "OverlordCocoon": "Overseer",
    "TransportOverlordCocoon": "OverlordTransport",
}
MODES = {
    "SiegeTankSieged": "SiegeTank",
    "LiberatorAG": "Liberator",
    "VikingAssault": "Viking",
    "VikingFighter": "Viking",
    "ThorAP": "Thor",
    "HellionTank": "Hellion",
    "LurkerMP": "Lurker",
    "LocustMP": "Locust",
    "ParasiticBombRelayDummy": "ParasiticBomb",
}


def loss_sources(deaths, halls):
    """One perspective. Stop the early count strictly before our first completed base loss."""
    cutoff = min(
        (h["tick"] for h in halls if h["ours"] and h["phase"] in ("main", "expansion")),
        default=None,
    )
    sources = {}
    windows = defaultdict(Counter)
    excluded = Counter()
    for sec, ours, victim, killer, *_ in deaths:
        if not ours:
            continue
        if victim in FREE:
            excluded["free"] += 1
            continue
        name = MORPHS.get(victim, victim)
        value = UNITS.get(name, BUILDINGS.get(name))
        if value is None:
            excluded[victim] += 1
            continue
        source = (killer or "?").removesuffix("Burrowed").removesuffix("Uprooted")
        source = MODES.get(source, source)
        stats = sources.setdefault(
            source,
            {
                "units": 0,
                "buildings": 0,
                "value": 0,
                "workers": 0,
                "early": 0,
                "victims": Counter(),
            },
        )
        stats["units" if name in UNITS else "buildings"] += 1
        stats["workers"] += int(victim in WORKERS)
        stats["value"] += value
        stats["victims"][victim] += 1
        if cutoff is None or round(sec * FPS) < cutoff:
            stats["early"] += value
        windows[source][int(sec // 30) * 30] += value
    for source, intervals in windows.items():
        peak = min(intervals, key=lambda t: (-intervals[t], t))
        sources[source].update(peak=peak, peak_value=intervals[peak])
    return {
        "first_base": cutoff / FPS if cutoff is not None else None,
        "sources": sources,
        "excluded": excluded,
    }
