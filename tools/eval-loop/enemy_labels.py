"""Omniscient opponent targets from Faster 1v1 replay tracker events."""

import itertools
from bisect import bisect_right
from math import isfinite
from operator import itemgetter

from clips import WORKERS
from maxout_roster import UNIT_NAMES, rosters
from play_review import clean

# Faster replays normally emit player stats every 160 loops (about 7.14 s).
STATS_PERIOD = 160
GAS_STRUCTURES = ("Assimilator", "Extractor", "Refinery")
ARMY = UNIT_NAMES - WORKERS - {"Overlord"}
STATS_FIELDS = (
    "m_scoreValueMineralsCollectionRate",
    "m_scoreValueVespeneCollectionRate",
    "m_scoreValueWorkersActiveCount",
)

# Researchable melee upgrades from the replay catalogs. Keep the actual
# tracker names, including historical research. A positive allowlist keeps
# sprays, dances, and tournament mod markers out of the training targets.
UPGRADES = {
    name.casefold(): name
    for name in [
        "AdeptPiercingAttack",
        "AnabolicSynthesis",
        "BansheeCloak",
        "BansheeSpeed",
        "BattlecruiserEnableSpecializations",
        "BattlecruiserBehemothReactor",
        "BlinkTech",
        "Burrow",
        "CentrificalHooks",
        "Charge",
        "ChitinousPlating",
        "CycloneLockOnDamageUpgrade",
        "CycloneLockOnRangeUpgrade",
        "CycloneRapidFireLaunchers",
        "DarkTemplarBlinkUpgrade",
        "DiggingClaws",
        "DrillClaws",
        "DurableMaterials",
        "EvolveGroovedSpines",
        "EvolveMuscularAugments",
        "ExtendedThermalLance",
        "Frenzy",
        "GlialReconstitution",
        "GraviticDrive",
        "HighCapacityBarrels",
        "HiSecAutoTracking",
        "HurricaneThrusters",
        "InfestorEnergyUpgrade",
        "InterferenceMatrix",
        "LiberatorAGRangeUpgrade",
        "LurkerRange",
        "MedivacCaduceusReactor",
        "MedivacIncreaseSpeedBoost",
        "MedivacRapidDeployment",
        "MicrobialShroud",
        "NeuralParasite",
        "NeosteelFrame",
        "ObserverGraviticBooster",
        "overlordspeed",
        "OverlordTransport",
        "PersonalCloaking",
        "PhoenixRangeUpgrade",
        "PsiStormTech",
        "PunisherGrenades",
        "ShieldWall",
        "SmartServos",
        "Stimpack",
        "TempestGroundAttackUpgrade",
        "TerranBuildingArmor",
        "TunnelingClaws",
        "VoidRaySpeedUpgrade",
        "WarpGateResearch",
        "zerglingattackspeed",
        "zerglingmovementspeed",
    ]
}
UPGRADES.update(
    (name.casefold(), name)
    for series in (
        "ProtossAirArmors",
        "ProtossAirWeapons",
        "ProtossGroundArmors",
        "ProtossGroundWeapons",
        "ProtossShields",
        "TerranInfantryArmors",
        "TerranInfantryWeapons",
        "TerranShipArmors",
        "TerranShipWeapons",
        "TerranVehicleAndShipArmors",
        "TerranVehicleArmors",
        "TerranVehicleWeapons",
        "ZergFlyerArmors",
        "ZergFlyerWeapons",
        "ZergGroundArmors",
        "ZergMeleeWeapons",
        "ZergMissileWeapons",
    )
    for level in (1, 2, 3)
    for name in (f"{series}Level{level}",)
)


def _stats(raw):
    minerals, gas, workers = (raw.get(field) for field in STATS_FIELDS)
    if (
        any(
            type(value) not in (int, float) or not isfinite(value) or value < 0
            for value in (minerals, gas)
        )
        or type(workers) is not int
        or workers < 0
    ):
        return None
    return float(minerals), float(gas), workers


def labels(events, side, ticks):
    """Return coverage at sorted target loops for tracker player 1 or 2.

    Events must be in their original chronological order. The caller bounds
    ticks by the replay header's duration. Loops with missing or stale player
    stats are omitted. Rates are the native collection rates, and workers are
    the tracker's active-worker count. Army counts include durable mobile
    support such as Overseers and normalize alternate combat modes.
    """
    if type(side) is not int or side not in (1, 2):
        raise ValueError("Expected a 1v1 tracker player ID")
    ticks = list(ticks)
    if not ticks:
        return {}
    if ticks[0] < 0 or any(a > b for a, b in itertools.pairwise(ticks)):
        raise ValueError("Expected sorted, nonnegative target loops")

    stats = []
    upgrade_events = []

    def observed():
        for event in events:
            loop = event["_gameloop"]
            if loop > ticks[-1]:
                return
            if event.get("m_playerId") == side:
                kind = event["_event"].rsplit(".", 1)[-1]
                if kind == "SPlayerStatsEvent":
                    stats.append((loop, _stats(event["m_stats"])))
                elif kind == "SUpgradeEvent":
                    name = UPGRADES.get(clean(event["m_upgradeTypeName"]).casefold())
                    if name is not None:
                        upgrade_events.append((loop, name, event.get("m_count", 1)))
            yield event

    snapshots = rosters(observed(), ticks[-1])[side]
    completed = set()
    upgrade_index = 0
    result = {}
    for tick in ticks:
        sample_index = bisect_right(stats, tick, key=itemgetter(0)) - 1
        if sample_index < 0:
            continue
        sample_loop, sample = stats[sample_index]
        if sample is None or tick - sample_loop >= STATS_PERIOD:
            continue

        while (
            upgrade_index < len(upgrade_events)
            and upgrade_events[upgrade_index][0] <= tick
        ):
            _, name, count = upgrade_events[upgrade_index]
            if count > 0:
                completed.add(name)
            else:
                completed.discard(name)
            upgrade_index += 1

        _, roster = snapshots[bisect_right(snapshots, tick, key=itemgetter(0)) - 1]
        minerals, gas, workers = sample
        result[tick] = {
            "minerals": minerals,
            "gas": gas,
            "workers": workers,
            "extractors": sum(roster[name] for name in GAS_STRUCTURES),
            "army": {name: roster[name] for name in sorted(roster.keys() & ARMY)},
            "upgrades": sorted(completed),
        }
    return result
