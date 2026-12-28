"""Extract attributable ability commands and tracker confirmations from SC2 replays."""

import gzip
import hashlib
import json
import math
import os
import sys
import tempfile
from bisect import bisect_left, bisect_right
from collections import Counter, defaultdict
from dataclasses import dataclass
from functools import cache
from pathlib import Path

from clips import ReplayCueError, _streams, hallucinated
from pair_events import COMMAND, expand_commands, record_player, tag
from replay_commands import RESET

# Replay ability links are patch-specific and distinct from SC2 API IDs.
# This catalog uses sc2reader LotV link data. The arena uses the 75689 wire build.
# Each subsequent profile inherits the previous link unless explicitly overridden.
# Link 0 removes an ability. The optional suffix is the command index.
PROFILES = (59587, 70154, 75689, 77379, 80949, 89720, 93333, 97364)
CATALOG = """
68,4:70|Detonate|Baneling BanelingBurrowed|self
70,4:72|Fungal Growth|Infestor InfestorBurrowed|point
71,4:73|Guardian Shield|Sentry|self
72,4:74|Repair|MULE|unit
75,4:77|Feedback|HighTemplar|unit
76,4:78|Mass Recall|Mothership|point
90,4:92|Calldown MULE|OrbitalCommand|point unit
91,4:93|Graviton Beam|Phoenix|unit
95,4:97|Spawn Changeling|Overseer OverseerSiegeMode|self
110,4:112|Neural Parasite|Infestor InfestorBurrowed|unit
111,4:113|Inject Larva|Queen|unit
112,4:114|Stimpack|Marauder|self
113,4:115|Extra Supplies|OrbitalCommand|unit
128,4:130|Repair|SCV MULE|unit
131,4:133|Stimpack|Marine|self
132,4:134.0|Cloak|Ghost|self
132,4:134.1|Decloak|Ghost|self
134,4:136|Heal|Medivac|unit
135,4:137|Siege Mode|SiegeTank|self
136,4:138|Unsiege|SiegeTankSieged|self
137,4:139.0|Cloak|Banshee|self
137,4:139.1|Decloak|Banshee|self
139,4:141|Scanner Sweep|OrbitalCommand|point
140,4:142|Yamato Cannon|Battlecruiser|unit
141,4:143|Assault Mode|VikingFighter|self
142,4:144|Fighter Mode|VikingAssault|self
145,4:147|Lift Off|CommandCenter|self
146,4:148|Land|CommandCenterFlying|point
148,4:150|Lift Off|Barracks|self
150,4:152|Lift Off|Factory|self
152,4:154|Lift Off|Starport|self
153,4:155|Land|FactoryFlying|point
154,4:156|Land|StarportFlying|point
156,4:158|Land|BarracksFlying|point
157,4:159|Lower Supply Depot|SupplyDepot|self
158,4:160|Raise Supply Depot|SupplyDepotLowered|self
176,4:178|Psionic Storm|HighTemplar|point
179,4:181|Build Interceptor|Carrier|self
194,4:196|Morph Brood Lord|Corruptor|self
218,4:220|Blink|Stalker|point
221,4:223|Morph Overseer|Overlord|self
690,1:693,2:310,4:312|Morph Transport Overlord|Overlord|self
228,4:230|Transform to Warp Gate|Gateway|self
0,7:704|Transform to Warp Gate|Gateway|self
229,4:231|Transform to Gateway|WarpGate|self
230,4:232|Lift Off|OrbitalCommand|self
231,4:233|Land|OrbitalCommandFlying|point
232,4:234|Force Field|Sentry|point
233,4:235|Phasing Mode|WarpPrism|self
234,4:236|Transport Mode|WarpPrismPhasing|self
238,4:240|Nuclear Strike|Ghost|point
241,4:243|EMP Round|Ghost|point
245,4:247|Transfuse|Queen|unit
255,4:257|Stimpack|Marine Marauder|self
256,4:258|Stimpack|Marauder|self
259,4:261.0|Generate Creep|Overlord OverlordTransport|self
259,4:261.1|Stop Generating Creep|Overlord OverlordTransport|self
261,4:263|Uproot|SpineCrawler|self
262,4:264|Uproot|SporeCrawler|self
263,4:265|Root|SpineCrawlerUprooted|point
264,4:266|Root|SporeCrawlerUprooted|point
265,4:267|Spawn Creep Tumor|CreepTumorBurrowed CreepTumorQueen CreepTumor|point
0,1:266,4:268|Auto-Turret|Raven|point
267,4:269.0|Merge Archon|HighTemplar DarkTemplar|self
267,4:269.1|Merge Archon|HighTemplar DarkTemplar|unit
268,4:270|Summon Nydus Worm|NydusNetwork|point
270,4:272|Charge|Zealot|unit
274,4:276|Contaminate|Overseer OverseerSiegeMode|unit
517,1:518,2:281,4:283|Corrosive Bile|Ravager|point
513,1:514,2:309,4:311|Morph Ravager|Roach|self
530,1:302,2:312,4:314|Explosive Payload|ThorAP|self
370,1:371,2:381,4:383|Blinding Cloud|Viper|point
372,1:373,2:383,4:385|Abduct|Viper|unit
375,1:376,2:386,4:388|Consume|Viper|unit
386,1:387,2:397,4:399|Burrow|WidowMine|self
387,1:388,2:398,4:400|Unburrow|WidowMineBurrowed|self
388,1:389,2:399,4:401|Widow Mine Target|WidowMineBurrowed|unit
397,1:398,2:404,4:406|Ignite Afterburners|Medivac|self
412,1:413,2:419,4:421|Revelation|Oracle|point
344,1:345,2:355,4:357|Mass Recall|MothershipCore|unit point
420,1:421,2:427,4:429|Photon Overcharge|MothershipCore|unit
461,1:462,2:468,4:470|Time Warp|Mothership MothershipCore|point
510,1:511,2:519,4:521|Caustic Spray|Corruptor|unit
514,1:515,2:522,4:524|Morph Lurker|Hydralisk|self
521,1:522,2:526,4:528|Purification Nova|Disruptor|point
523,1:524,2:528,4:530|Lock On|Cyclone|unit
525,1:526,2:530,4:532|Cancel Lock On|Cyclone|self
527,1:528,2:532,4:534|Tactical Jump|Battlecruiser|point
529,1:530,2:534,4:536|High Impact Payload|Thor|self
534,2:538,4:540.0|Pulsar Beam On|Oracle|self
534,2:538,4:540.1|Pulsar Beam Off|Oracle|self
540,2:544,4:546|Swoop|LocustMPFlying|point
543,2:547,4:549|Prismatic Alignment|VoidRay|self
599,2:603,4:605|Stasis Ward|Oracle|point
603,2:607,4:609|Parasitic Bomb|Viper|unit
604,2:608,4:610|Psionic Transfer|Adept|point
629,2:633,4:635|Cancel Psionic Transfer|Adept|self
630,2:634,4:636|Cancel Psionic Transfer|AdeptPhaseShift|self
607,2:611,4:613|Hold Fire|LurkerMPBurrowed|self
608,2:612,4:614|Enable Fire|LurkerMPBurrowed|self
611,2:615,4:617|Defender Mode|Liberator|point
612,2:616,4:618|Fighter Mode|LiberatorAG|self
626,2:630,4:632|KD8 Charge|Reaper|point
683,2:687,4:689|Shadow Stride|DarkTemplar|point
0,6:699|Dash|Hydralisk|self
0,3:696,4:700,6:701|Microbial Shroud|Infestor InfestorBurrowed|point
0,6:702|Restore Shields|ShieldBattery|unit
687,1:688,2:696,3:697,4:702,6:703|Spawn Locusts|SwarmHostMP SwarmHostBurrowedMP|point
688,1:691,2:699,3:700,4:705,6:706,7:707|Cancel Prismatic Alignment|VoidRay|self
693,1:696,2:703,3:704,4:709,6:710,7:711|Steady Targeting|Ghost|unit
698,1:701,2:708,3:709,4:714,6:715,7:716|Observer Mode|ObserverSiegeMode|self
699,1:702,2:709,3:710,4:715,6:716,7:717|Surveillance Mode|Observer|self
700,1:703,2:710,3:711,4:716,6:717,7:718|Oversight Mode|Overseer|self
701,1:704,2:711,3:712,4:717,6:718,7:719|Overseer Mode|OverseerSiegeMode|self
702,1:705,2:712,3:713,4:718,6:719,7:720|Interference Matrix|Raven|unit
704,1:707,2:714,3:715,4:720,6:721,7:722|Repair Drone Heal|RavenRepairDrone|unit
705,1:708,2:715,3:716,4:721,6:722,7:723|Anti-Armor Missile|Raven|unit
706,1:709,2:716,3:717,4:722,6:723,7:724|Chrono Boost|Nexus|unit
707,1:710,2:717,3:718,4:723,6:724,7:725|Strategic Recall|Nexus|point
0,5:729,6:730,7:731|Morph Baneling|Zergling|self
0,6:731,7:732|Cloaking Field|Mothership|self
0,6:732,7:733|Energy Recharge|Nexus|unit
0,6:733,7:734|Salvage|Bunker MissileTurret|self
260,4:262|Spawn Creep Tumor|Queen|point
63,4:65,6:0|Salvage|Bunker MissileTurret|self
0,4:698,6:0|Battery Overcharge|Nexus|unit
711,1:714,2:282,4:0|Restore Shields|ShieldBattery|unit
364,1:365,2:375,4:377|Burrow|SwarmHostMP|self
365,1:366,2:376,4:378|Unburrow|SwarmHostBurrowedMP|self
65,4:67|Hold Fire|Ghost|self
66,4:68|Enable Fire|Ghost|self
78,4:80|Hallucinate Archon|Sentry|none
79,4:81|Hallucinate Colossus|Sentry|none
80,4:82|Hallucinate High Templar|Sentry|none
81,4:83|Hallucinate Immortal|Sentry|none
82,4:84|Hallucinate Phoenix|Sentry|none
83,4:85|Hallucinate Probe|Sentry|none
84,4:86|Hallucinate Stalker|Sentry|none
85,4:87|Hallucinate Void Ray|Sentry|none
86,4:88|Hallucinate Warp Prism|Sentry|none
87,4:89|Hallucinate Zealot|Sentry|none
396,1:397,2:403,4:405|Hallucinate Oracle|Sentry|none
541,2:545,4:547|Hallucinate Disruptor|Sentry|none
542,2:546,4:548|Hallucinate Adept|Sentry|none
195,4:197|Burrow|Baneling|self
196,4:198|Unburrow|BanelingBurrowed|self
197,4:199|Burrow|Drone|self
198,4:200|Unburrow|DroneBurrowed|self
199,4:201|Burrow|Hydralisk|self
200,4:202|Unburrow|HydraliskBurrowed|self
201,4:203|Burrow|Roach|self
202,4:204|Unburrow|RoachBurrowed|self
203,4:205|Burrow|Zergling|self
204,4:206|Unburrow|ZerglingBurrowed|self
215,4:217|Burrow|Queen|self
216,4:218|Unburrow|QueenBurrowed|self
219,4:221|Burrow|Infestor|self
220,4:222|Unburrow|InfestorBurrowed|self
225,4:227|Burrow|Ultralisk|self
226,4:228|Unburrow|UltraliskBurrowed|self
393,1:394,2:303,4:305|Burrow|LurkerMP|self
394,1:395,2:304,4:306|Unburrow|LurkerMPBurrowed|self
518,1:519,2:307,4:309|Burrow|Ravager|self
519,1:520,2:308,4:310|Unburrow|RavagerBurrowed|self
138,4:140.0|Load|Medivac|unit
138,4:140.1|Unload All|Medivac|point unit self
138,4:140.2|Unload|Medivac|point unit
138,4:140.3|Unload Unit|Medivac|unit
138,4:140.4|Load Nearby|Medivac|self
143,4:145.0|Load|Bunker|unit
143,4:145.1|Unload All|Bunker|point unit self
143,4:145.2|Unload|Bunker|point unit
143,4:145.3|Unload Unit|Bunker|unit
143,4:145.4|Load Nearby|Bunker|self
144,4:146.0|Load|CommandCenter|unit
144,4:146.1|Unload All|CommandCenter|point unit self
144,4:146.2|Unload|CommandCenter|point unit
144,4:146.3|Unload Unit|CommandCenter|unit
144,4:146.4|Load Nearby|CommandCenter|self
171,4:173.0|Load|WarpPrism|unit
171,4:173.1|Unload All|WarpPrism|point unit self
171,4:173.2|Unload|WarpPrism|point unit
171,4:173.3|Unload Unit|WarpPrism|unit
171,4:173.4|Load Nearby|WarpPrism|self
217,4:219.0|Load|NydusCanal|unit
217,4:219.1|Unload All|NydusCanal|point unit self
217,4:219.2|Unload|NydusCanal|point unit
217,4:219.3|Unload Unit|NydusCanal|unit
217,4:219.4|Load Nearby|NydusCanal|self
533,2:537,4:539.0|Load|NydusNetwork|unit
533,2:537,4:539.1|Unload All|NydusNetwork|point unit self
211,1:0,2:211,4:213.0|Load|OverlordTransport|unit
211,1:0,2:211,4:213.1|Unload All|OverlordTransport|point unit self
211,1:0,2:211,4:213.2|Unload|OverlordTransport|point unit
211,1:0,2:211,4:213.3|Unload Unit|OverlordTransport|unit
211,1:0,2:211,4:213.4|Load Nearby|OverlordTransport|self
""".strip()


@dataclass(frozen=True)
class Ability:
    name: str
    casters: frozenset
    targets: frozenset


WORKER_GATHER_LINKS_75689 = {
    (119, 0): Ability("MineralWalk/Gather", frozenset({"SCV", "MULE"}), frozenset({"unit"})),
    (120, 0): Ability("MineralWalk/Gather", frozenset({"Probe"}), frozenset({"unit"})),
    (184, 0): Ability("MineralWalk/Gather", frozenset({"Drone"}), frozenset({"unit"})),
}

# SC2 API wire ability IDs (used in proxy sent.json / p2_sent.json on Base75689).
WIRE_ABILITY_NAMES = {
    74: "Fungal Growth",
    76: "Guardian Shield",
    140: "Feedback",
    249: "Neural Parasite",
    253: "Stimpack",
    295: "MineralWalk/Gather",
    298: "MineralWalk/Gather",
    316: "Repair",
    380: "Stimpack",
    388: "Siege Mode",
    390: "Unsiege",
    1036: "Psionic Storm",
    1183: "MineralWalk/Gather",
    1442: "Blink",
    1526: "Force Field",
    1628: "EMP Round",
    1664: "Transfuse",
    2146: "Revelation",
    2338: "Corrosive Bile",
    2375: "Pulsar Beam On",
    2376: "Pulsar Beam Off",
    2544: "Psionic Transfer",
    2588: "KD8 Charge",
    2714: "Steady Targeting",
    3666: "MineralWalk/Gather",
    3675: "Stimpack",
    3685: "Repair",
    3687: "Blink",
}


@cache
def ability_catalog(build, include_worker_gather=False):
    profiles = [i for i, version in enumerate(PROFILES) if version <= build]
    if not profiles:
        return {}
    profile = profiles[-1]
    catalog = {}
    for line in CATALOG.splitlines():
        codes, name, casters, targets = line.split("|")
        links, _, index = codes.partition(".")
        first, *changes = links.split(",")
        link = int(first)
        for change in changes:
            start, replaced = map(int, change.split(":"))
            if start > profile:
                break
            link = replaced
        if link:
            code = link, int(index or 0)
            if code in catalog:
                raise ValueError(f"Duplicate replay ability {build} {code} {name}")
            catalog[code] = Ability(name, frozenset(casters.split()), frozenset(targets.split()))
    if build == 75689:
        # The current arena data patch runs on an older wire build (+5 shift on 703+ links).
        # These links are also recorded by the arena's macro-command analysis.
        catalog[708, 0] = catalog[703, 0]
        catalog[713, 0] = Ability("Observer Mode", frozenset({"ObserverSiegeMode"}), frozenset({"self"}))
        catalog[721, 0] = catalog[716, 0]
        catalog[730, 0] = Ability("Energy Recharge", frozenset({"Nexus"}), frozenset({"unit"}))
        if include_worker_gather:
            catalog.update(WORKER_GATHER_LINKS_75689)
    return catalog


# Only named products with a creator are counted. Relay effects and descendants
# can be born several times from the same cast and have different creator abilities.
PRODUCTS = {
    "AdeptPhaseShift": "Psionic Transfer",
    "BuildAutoTurret": "Auto-Turret",
    "BuildCreepTumor": "Spawn Creep Tumor",
    "BuildNydusCanal": "Summon Nydus Worm",
    "BuildOracleStasisTrap": "Stasis Ward",
    "CalldownMULE": "Calldown MULE",
    "ForceField": "Force Field",
    "KD8Charge": "KD8 Charge",
    "ParasiticBomb": "Parasitic Bomb",
    "PurificationNovaTargeted": "Purification Nova",
    "RavagerCorrosiveBile": "Corrosive Bile",
    "ScannerSweep": "Scanner Sweep",
    "SpawnChangeling": "Spawn Changeling",
}
MODES = {
    ("SiegeTank", "SiegeTankSieged"): "Siege Mode",
    ("SiegeTankSieged", "SiegeTank"): "Unsiege",
    ("VikingFighter", "VikingAssault"): "Assault Mode",
    ("VikingAssault", "VikingFighter"): "Fighter Mode",
    ("Liberator", "LiberatorAG"): "Defender Mode",
    ("LiberatorAG", "Liberator"): "Fighter Mode",
    ("Thor", "ThorAP"): "High Impact Payload",
    ("ThorAP", "Thor"): "Explosive Payload",
    ("WarpPrism", "WarpPrismPhasing"): "Phasing Mode",
    ("WarpPrismPhasing", "WarpPrism"): "Transport Mode",
    ("Observer", "ObserverSiegeMode"): "Surveillance Mode",
    ("ObserverSiegeMode", "Observer"): "Observer Mode",
    ("Overseer", "OverseerSiegeMode"): "Oversight Mode",
    ("OverseerSiegeMode", "Overseer"): "Overseer Mode",
    ("SupplyDepot", "SupplyDepotLowered"): "Lower Supply Depot",
    ("SupplyDepotLowered", "SupplyDepot"): "Raise Supply Depot",
    ("Gateway", "WarpGate"): "Transform to Warp Gate",
    ("WarpGate", "Gateway"): "Transform to Gateway",
    ("WidowMine", "WidowMineBurrowed"): "Burrow",
    ("WidowMineBurrowed", "WidowMine"): "Unburrow",
    ("SwarmHostMP", "SwarmHostBurrowedMP"): "Burrow",
    ("SwarmHostBurrowedMP", "SwarmHostMP"): "Unburrow",
}
for unit in ("Baneling", "Drone", "Hydralisk", "Infestor", "LurkerMP", "Queen",
             "Ravager", "Roach", "Ultralisk", "Zergling"):
    MODES[unit, unit + "Burrowed"] = "Burrow"
    MODES[unit + "Burrowed", unit] = "Unburrow"
for unit in ("Barracks", "CommandCenter", "Factory", "OrbitalCommand", "Starport"):
    MODES[unit, unit + "Flying"] = "Lift Off"
    MODES[unit + "Flying", unit] = "Land"
for unit in ("SpineCrawler", "SporeCrawler"):
    MODES[unit, unit + "Uprooted"] = "Uproot"
    MODES[unit + "Uprooted", unit] = "Root"


def text_field(value):
    return value.decode(errors="replace") if isinstance(value, bytes) else value


@dataclass
class Tracker:
    users: dict
    units: dict
    illusions: set
    confirmations: list

    def at(self, unit, tick):
        for loop, side, name in reversed(self.units.get(unit, ())):
            if loop <= tick:
                return side, name
        return None, None


def tracker_facts(events):
    facts = Tracker({}, defaultdict(list), set(), [])
    products = set()
    alive = {}
    for event in events:
        kind = event["_event"].rsplit(".", 1)[-1]
        if kind == "SPlayerSetupEvent":
            record_player(facts.users, event)
            continue
        if kind not in ("SUnitInitEvent", "SUnitBornEvent", "SUnitTypeChangeEvent",
                        "SUnitOwnerChangeEvent", "SUnitDiedEvent"):
            continue
        tick = event["_gameloop"]
        unit = tag(event)
        previous_side, previous_name = alive.get(unit, (None, None))
        side = event.get("m_controlPlayerId", previous_side)
        name = text_field(event.get("m_unitTypeName", previous_name))
        if kind == "SUnitDiedEvent":
            alive.pop(unit, None)
            facts.units[unit].append((tick, None, None))
            continue
        if kind == "SUnitBornEvent" and hallucinated(event):
            facts.illusions.add(unit)
        alive[unit] = side, name
        facts.units[unit].append((tick, side, name))
        if kind in ("SUnitBornEvent", "SUnitInitEvent"):
            created = text_field(event.get("m_creatorAbilityName"))
            ability = PRODUCTS.get(created)
            if not ability and created and created.startswith("Hallucination"):
                ability = "Hallucinate " + created.removeprefix("Hallucination")
                for old, new in (("HighTemplar", "High Templar"), ("VoidRay", "Void Ray"),
                                 ("WarpPrism", "Warp Prism")):
                    ability = ability.replace(old, new)
            creator = tag(event, "m_creatorUnit")
            owner, caster = alive.get(creator, (None, None))
            if ability and owner in (1, 2) and caster and unit not in products:
                products.add(unit)
                point = [event["m_x"], event["m_y"]]
                facts.confirmations.append(
                    (tick, owner, ability, creator, caster, "tracker product", point)
                )
            elif name == "OracleStasisTrap" and side in (1, 2) and unit not in products:
                # Ward births on some patches carry a location and owner
                # but omit the creator fields entirely.
                products.add(unit)
                facts.confirmations.append(
                    (tick, side, "Stasis Ward", None, "Oracle", "tracker ward birth",
                     [event["m_x"], event["m_y"]])
                )
        elif (
            kind == "SUnitTypeChangeEvent"
            and side in (1, 2)
            and (ability := MODES.get((previous_name, name)))
        ):
            facts.confirmations.append(
                (tick, side, ability, unit, previous_name, "tracker mode", None)
            )
    return facts


def deselect(selected, mask):
    kind, value = next(iter(mask.items()))
    if kind == "None" or kind == "OneIndices" and not value:
        return selected
    if kind == "ZeroIndices" and not value:
        return ()
    if kind == "Mask":
        length, bits = value
        if not bits:
            return selected
        if selected is not None and length == len(selected) and bits == (1 << length) - 1:
            return ()
        # The bit order after the first byte also depends on the unexposed
        # position in the packed stream. Wait for a known selection reset.
        return None
    if selected is None or any(i >= len(selected) for i in value):
        return None
    if kind == "ZeroIndices":
        return tuple(selected[i] for i in value)
    if kind == "OneIndices":
        removed = set(value)
        return tuple(unit for i, unit in enumerate(selected) if i not in removed)
    return None


def update_selection(slots, event, kind):
    if kind == "SSelectionDeltaEvent":
        slot = event["m_controlGroupId"]
        delta = event["m_delta"]
        selected = deselect(slots.get(slot, ()), delta["m_removeMask"])
        slots[slot] = None if selected is None else tuple(sorted(set(selected).union(delta["m_addUnitTags"])))
    elif kind == "SControlGroupUpdateEvent":
        slot = event["m_controlGroupIndex"]
        operation = event["m_controlGroupUpdate"]
        current = slots.get(10, ())
        if operation in (0, 4):
            slots[slot] = current
        elif operation in (1, 5):
            old = deselect(slots.get(slot, ()), event["m_mask"])
            slots[slot] = None if old is None or current is None else tuple(sorted(set(old).union(current)))
        elif operation == 2:
            slots[10] = deselect(slots.get(slot, ()), event["m_mask"])
        elif operation == 3:
            slots[slot] = ()


def position(value):
    return [value["x"] / 4096, value["y"] / 4096] if value else None


def destination(data, ability, facts, tick):
    if "TargetUnit" in data:
        target = data["TargetUnit"]
        unit = target.get("m_tag")
        side, name = facts.at(unit, tick)
        if name is None:
            side, name = facts.at(unit, tick - 1)
        if side is None:
            side = target.get("m_snapshotControlPlayerId")
        return "unit", name, side, position(target.get("m_snapshotPoint")), unit
    if "TargetPoint" in data:
        return "point", None, None, position(data["TargetPoint"]), None
    target_kind = "self" if "self" in ability.targets else "none" if "none" in ability.targets else "unknown"
    return target_kind, None, None, None, None


def row(tick, side, ability, casters, dest, code=None, confirmation=None):
    kind, name, target_side, point, unit = dest
    return {
        "loop": tick,
        "side": side,
        "ability": ability,
        "casters": dict(casters),
        "target_kind": kind,
        "target_type": name,
        "target_side": target_side,
        "target_tag": unit,
        "point": point,
        "code": list(code) if code else None,
        "evidence": "confirmed" if confirmation else "attempt",
        "confirmation": confirmation,
    }


def command_rows(events, facts, build):
    catalog = ability_catalog(build)
    selections = defaultdict(dict)
    for event in expand_commands(events):
        kind = event["_event"]
        if kind not in (COMMAND, RESET, "NNet.Game.SSelectionDeltaEvent",
                        "NNet.Game.SControlGroupUpdateEvent"):
            continue
        uid = (event.get("_userid") or {}).get("m_userId")
        side = facts.users.get(uid)
        if not side:
            continue
        slots = selections[uid]
        if kind != COMMAND:
            if kind != RESET:
                update_selection(slots, event, kind.rsplit(".", 1)[-1])
            continue
        # Target update events carry an inherited ability. They can update
        # Smart orders but do not independently identify a spell attempt.
        if event.get("_target_update") or not (raw := event.get("m_abil")):
            continue
        code = raw.get("m_abilLink"), raw.get("m_abilCmdIndex")
        ability = catalog.get(code)
        if not ability:
            continue
        tick = event["_gameloop"]
        dest = destination(event.get("m_data") or {}, ability, facts, tick)
        if dest[0] not in ability.targets:
            continue
        selected = slots.get(10)
        casters = {}
        known = False
        for unit in selected or ():
            # Tracker ordering wins on same-loop type changes. The old form
            # is unavailable to the command filter, so the mode may appear
            # only as a tracker confirmation on that loop.
            owner, name = facts.at(unit, tick)
            if owner is None:
                owner, name = facts.at(unit, tick - 1)
            if owner != side or unit in facts.illusions:
                continue
            known = True
            if name in ability.casters:
                casters[unit] = name
        if known and not casters:
            continue
        yield row(tick, side, ability.name, Counter(casters.values()), dest, code), set(casters)


def extract(facts, commands, build):
    result = []
    pending = defaultdict(list)
    for event, casters in command_rows(commands, facts, build):
        result.append(event)
        pending[event["side"], event["ability"]].append((event, casters))
    for tick, side, ability, caster_tag, caster, source, at in facts.confirmations:
        # For a known creator, only a recent command selecting the same
        # unit is eligible. Ambiguous overlapping attempts stay attempts.
        attempts = pending[side, ability]
        loop = lambda pair: pair[0]["loop"]
        first = bisect_left(attempts, tick - (448 if caster_tag is None else 64), key=loop)
        last = bisect_right(attempts, tick, key=loop)
        recent = attempts[first:last]
        if caster_tag is None:
            # Tracker coordinates are whole tiles. Match an observed ward
            # only to one command on that tile in the prior twenty seconds.
            matches = [
                event for event, _ in recent
                if event["point"]
                and [math.floor(value) for value in event["point"]] == at
                and event["evidence"] == "attempt"
            ]
        else:
            matches = [
                event for event, tags in recent if caster_tag in tags
            ]
        if len(matches) == 1:
            event = matches[0]
            event["evidence"] = "confirmed"
            event["confirmation"] = source
            event.setdefault("confirmed_loop", tick)
        else:
            kind = "self" if source == "tracker mode" and ability not in ("Land", "Root", "Defender Mode") else "unknown"
            result.append(row(tick, side, ability, {caster: 1} if caster_tag is not None else {},
                              (kind, None, None, None, None), confirmation=source))
    return sorted(result, key=lambda event: event["loop"])


def decode(path):
    """Decode supported orders and retain tracker evidence on unsupported builds."""
    path = Path(path)
    arena_libs = str(Path.home() / "sc2-local-arena/pylibs")
    if arena_libs not in sys.path:
        sys.path.append(arena_libs)
    try:
        with _streams(path) as (archive, header, protocol):
            build = header["m_version"]["m_baseBuild"]
            tracker = archive.read_file("replay.tracker.events")
            if not tracker:
                raise ReplayCueError("Missing tracker stream")
            facts = tracker_facts(protocol.decode_replay_tracker_events(tracker))
            commands = archive.read_file("replay.game.events")
            if not commands:
                raise ReplayCueError("Missing command stream")
            has_commands = bool(facts.users and ability_catalog(build))
            events = extract(facts, protocol.decode_replay_game_events(commands) if has_commands else (), build)
            data = {"build": build, "end": header["m_elapsedGameLoops"], "commands": has_commands, "events": events}
            if not has_commands:
                data["error"] = "Missing replay player mapping or ability catalog"
            return data
    except Exception as exc:
        if not isinstance(exc, (ReplayCueError, TypeError)) and type(exc).__module__ != "s2protocol.decoders":
            raise
        from pro import _replay_tools

        tools = _replay_tools()
        archive = tools.StdlibMPQArchive(str(path))
        protocol = tools.StdlibS2Protocol
        header = protocol.decode_replay_header(archive.header["user_data_header"]["content"])
        build = header["m_version"]["m_baseBuild"]
        raw = archive.read_file("replay.tracker.events")
        facts = tracker_facts(protocol.decode_replay_tracker_events(raw)) if raw else Tracker({}, {}, set(), [])
        return {
            "build": build,
            "end": header["m_elapsedGameLoops"],
            "commands": False,
            "events": extract(facts, (), build),
            "error": f"{type(exc).__name__}: {str(exc)[:120]}",
        }


CACHE_VERSION = 2


def current_cache_version(data):
    # The 5.0.14 mapping was refined after the first scan of this archive.
    if data["commands"] and 93333 <= data["build"] < 96883:
        return CACHE_VERSION + 1
    return CACHE_VERSION


def cached(path, cache_dir, sha=None):
    path, cache_dir = Path(path), Path(cache_dir)
    with path.open("rb") as stream:
        actual = hashlib.file_digest(stream, "sha256").hexdigest()
    if sha is not None and actual != sha:
        raise ValueError(f"Replay digest differs for {path}")
    for version in (CACHE_VERSION + 1, CACHE_VERSION):
        dest = cache_dir / f"v{version}-{actual}.json.gz"
        if dest.is_file():
            with gzip.open(dest, "rt") as stream:
                data = json.load(stream)
            if current_cache_version(data) == version:
                return data
    data = decode(path)
    dest = cache_dir / f"v{current_cache_version(data)}-{actual}.json.gz"
    cache_dir.mkdir(exist_ok=True, parents=True)
    with tempfile.NamedTemporaryFile(dir=cache_dir, delete=False) as stream:
        temp = Path(stream.name)
    try:
        with gzip.open(temp, "wt", compresslevel=2) as stream:
            json.dump(data, stream, separators=(",", ":"))
        os.replace(temp, dest)
    finally:
        temp.unlink(missing_ok=True)
    return data
