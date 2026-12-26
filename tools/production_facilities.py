"""Facility groups and nominal LotV production timings."""

# Graph 19: Facility group mappings & LotV Faster real-time build times (sec)
PROD_FACILITY_GROUP: dict[str, tuple[str, str]] = {
    # Protoss: (race, facility_group)
    "Gateway": ("Protoss", "Gateway"),
    "WarpGate": ("Protoss", "Gateway"),
    "RoboticsFacility": ("Protoss", "Robo"),
    "Stargate": ("Protoss", "Stargate"),
    "Nexus": ("Protoss", "Nexus"),
    # Terran
    "Barracks": ("Terran", "Barracks"),
    "BarracksFlying": ("Terran", "Barracks"),
    "Factory": ("Terran", "Factory"),
    "FactoryFlying": ("Terran", "Factory"),
    "Starport": ("Terran", "Starport"),
    "StarportFlying": ("Terran", "Starport"),
    "CommandCenter": ("Terran", "CommandCenter"),
    "CommandCenterFlying": ("Terran", "CommandCenter"),
    "OrbitalCommand": ("Terran", "CommandCenter"),
    "OrbitalCommandFlying": ("Terran", "CommandCenter"),
    "PlanetaryFortress": ("Terran", "CommandCenter"),
    # Zerg
    "Hatchery": ("Zerg", "Hatchery"),
    "Lair": ("Zerg", "Hatchery"),
    "Hive": ("Zerg", "Hatchery"),
    "Queen": ("Zerg", "Queen"),
    "QueenBurrowed": ("Zerg", "Queen"),
}

# Reactor addons contribute +1 parallel production slot to their Terran facility group
REACTOR_SLOT_GROUP: dict[str, str] = {
    "BarracksReactor": "Barracks",
    "FactoryReactor": "Factory",
    "StarportReactor": "Starport",
}

RACE_FACILITY_GROUPS: dict[str, tuple[str, ...]] = {
    "Protoss": ("Gateway", "Robo", "Stargate", "Nexus"),
    "Terran": ("Barracks", "Factory", "Starport", "CommandCenter"),
    "Zerg": ("Hatchery", "Queen"),
}

# Unit real-time training seconds (LotV Faster = 22.4 loops/sec) -> (facility_group, build_sec, wg_cd_sec)
TRAINED_UNIT_BUILD_SEC: dict[str, tuple[str, float, float]] = {
    # Protoss Gateway / WarpGate
    "Zealot": ("Gateway", 27.0, 20.0),
    "Stalker": ("Gateway", 30.0, 23.0),
    "Adept": ("Gateway", 30.0, 20.0),
    "Sentry": ("Gateway", 26.0, 23.0),
    "HighTemplar": ("Gateway", 39.0, 32.0),
    "DarkTemplar": ("Gateway", 39.0, 32.0),
    # Protoss Robo
    "Observer": ("Robo", 21.0, 21.0),
    "WarpPrism": ("Robo", 36.0, 36.0),
    "Immortal": ("Robo", 39.0, 39.0),
    "Colossus": ("Robo", 54.0, 54.0),
    "Disruptor": ("Robo", 36.0, 36.0),
    # Protoss Stargate
    "Phoenix": ("Stargate", 25.0, 25.0),
    "Oracle": ("Stargate", 37.0, 37.0),
    "VoidRay": ("Stargate", 43.0, 43.0),
    "Tempest": ("Stargate", 43.0, 43.0),
    "Carrier": ("Stargate", 64.0, 64.0),
    # Protoss Nexus
    "Probe": ("Nexus", 12.0, 12.0),
    # Terran Barracks
    "Marine": ("Barracks", 18.0, 18.0),
    "Marauder": ("Barracks", 21.0, 21.0),
    "Reaper": ("Barracks", 32.0, 32.0),
    "Ghost": ("Barracks", 29.0, 29.0),
    # Terran Factory
    "Hellion": ("Factory", 21.0, 21.0),
    "HellionTank": ("Factory", 21.0, 21.0),
    "WidowMine": ("Factory", 21.0, 21.0),
    "Cyclone": ("Factory", 32.0, 32.0),
    "SiegeTank": ("Factory", 32.0, 32.0),
    "Thor": ("Factory", 43.0, 43.0),
    # Terran Starport
    "VikingFighter": ("Starport", 30.0, 30.0),
    "Medivac": ("Starport", 30.0, 30.0),
    "Liberator": ("Starport", 43.0, 43.0),
    "Raven": ("Starport", 34.0, 34.0),
    "Banshee": ("Starport", 43.0, 43.0),
    "Battlecruiser": ("Starport", 64.0, 64.0),
    # Terran CommandCenter
    "SCV": ("CommandCenter", 12.0, 12.0),
}

# Zerg units spawned from Larva -> larva consumed per born unit (Zergling spawns 2 per 1 Larva)
ZERG_LARVA_CONSUMED: dict[str, float] = {
    "Drone": 1.0,
    "Overlord": 1.0,
    "Zergling": 0.5,
    "Roach": 1.0,
    "Hydralisk": 1.0,
    "Mutalisk": 1.0,
    "Corruptor": 1.0,
    "Infestor": 1.0,
    "SwarmHostMP": 1.0,
    "Ultralisk": 1.0,
    "Viper": 1.0,
}
