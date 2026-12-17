"""Match recorded orders to unit histories and worker casualties in production replays.

Selections establish neither successful execution nor what the bot saw.
Only count fully known selections updated on the command's own game loop.
"""

import math
import sys
from bisect import bisect_right
from collections import Counter, defaultdict, deque
from dataclasses import dataclass, field
from pathlib import Path
from typing import NamedTuple

from clips import WORKERS, ReplayCueError, _streams, hallucinated
from play_review import FPS, clean

if str(Path(__file__).resolve().parents[1]) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from replay_commands import COMMAND, expand_commands

WINDOW = round(10 * FPS)
WORKER_GROUP_SIZE = 5

# Only count known ground forms. Tracker events do not reveal temporary
# lifts, so these are review candidates. Colossi can take anti-air fire.
GROUND_TARGETS = frozenset(
    [
        "Marine",
        "Marauder",
        "Reaper",
        "Ghost",
        "Hellion",
        "HellionTank",
        "SiegeTank",
        "SiegeTankSieged",
        "Thor",
        "ThorAP",
        "Cyclone",
        "WidowMine",
        "WidowMineBurrowed",
        "VikingAssault",
        "SCV",
        "Zealot",
        "Stalker",
        "Sentry",
        "Adept",
        "HighTemplar",
        "DarkTemplar",
        "Archon",
        "Immortal",
        "Disruptor",
        "Probe",
        "Zergling",
        "Baneling",
        "Roach",
        "Ravager",
        "Hydralisk",
        "Queen",
        "LurkerMP",
        "LurkerMPBurrowed",
        "Infestor",
        "SwarmHostMP",
        "Ultralisk",
        "Drone",
        "Nexus",
        "CommandCenter",
        "OrbitalCommand",
        "PlanetaryFortress",
        "Hatchery",
        "Lair",
        "Hive",
        "Bunker",
        "PhotonCannon",
        "SpineCrawler",
        "SporeCrawler",
        "ShieldBattery",
        "MissileTurret",
    ]
)
AIR_ONLY = frozenset({"Corruptor", "VikingFighter", "Phoenix", "Liberator"})


class OrderEvidence(NamedTuple):
    worker_orders: list
    obstacle_attacks: list
    bunker_retries: list
    air_focus: list
    brood_morphs: list
    worker_moves: list
    trains: list
    reversals: list
    combat_morphs: list
    larva_starts: list
    repairs: list


@dataclass
class Tracker:
    side: int
    history: dict = field(default_factory=lambda: defaultdict(list))
    bunkers: list = field(default_factory=list)
    indices: dict = field(default_factory=dict)
    enemy_kills: dict = field(default_factory=dict)
    death_points: dict = field(default_factory=dict)
    deaths: list = field(default_factory=list)
    illusions: set = field(default_factory=set)
    last_tick: int = 0

    def unit_at(self, tag, tick):
        for time, owner, unit in reversed(self.history.get(tag, ())):
            if time <= tick:
                return owner, unit
        return None, None


def read_tracker(events, side, unit_tag):
    """Use full recycled tags and the current owner and type at death."""
    users = set()
    units = {}
    facts = Tracker(side)
    for event in events:
        facts.last_tick = event["_gameloop"]
        kind = event["_event"].rsplit(".", 1)[-1]
        if (
            kind == "SPlayerSetupEvent"
            and event["m_playerId"] == side
            and type(event.get("m_userId")) is int
        ):
            users.add(event["m_userId"])
        if "m_unitTagIndex" not in event:
            continue
        tag = unit_tag(event["m_unitTagIndex"], event["m_unitTagRecycle"])
        if kind in ("SUnitBornEvent", "SUnitInitEvent"):
            facts.indices[tag] = event["m_unitTagIndex"]
        if kind == "SUnitBornEvent" and hallucinated(event):
            facts.illusions.add(tag)
        owner, unit = units.get(tag, (None, None))
        if kind == "SUnitDiedEvent":
            units.pop(tag, None)
            facts.history[tag].append((event["_gameloop"], None, None))
            if owner == side and event.get("m_killerPlayerId") == 3 - side:
                facts.enemy_kills[tag] = event["_gameloop"]
                if unit in WORKERS:
                    facts.deaths.append((event["_gameloop"], tag))
                    if event.get("m_x") is not None and event.get("m_y") is not None:
                        facts.death_points[tag] = [event["m_x"], event["m_y"]]
        elif kind in (
            "SUnitBornEvent",
            "SUnitInitEvent",
            "SUnitTypeChangeEvent",
            "SUnitOwnerChangeEvent",
        ):
            units[tag] = (
                event.get("m_controlPlayerId", owner),
                clean(event.get("m_unitTypeName", unit)),
            )
            facts.history[tag].append((event["_gameloop"], *units[tag]))
            if kind in ("SUnitInitEvent", "SUnitBornEvent") and units[tag] == (
                side,
                "Bunker",
            ):
                facts.bunkers.append((event["_gameloop"], event["m_x"], event["m_y"]))
    if len(users) != 1:
        raise ReplayCueError(f"No unique replay user for player {side}")
    return users.pop(), facts


def combat_morphs(facts):
    """Follow each egg on its full unit tag until it changes type or dies."""
    targets = {
        "LurkerMPEgg": ("Lurker", "LurkerMP"),
        "BroodLordCocoon": ("Brood Lord", "BroodLord"),
    }
    rows = []
    for tag, history in facts.history.items():
        if tag in facts.illusions:
            continue
        active = None
        for tick, owner, unit in history:
            if active:
                if owner == facts.side and unit == active:
                    continue
                row["end"] = tick
                if owner == facts.side and unit == targets[active][1]:
                    row["outcome"] = "Completed"
                elif owner is None and facts.enemy_kills.get(tag) == tick:
                    row["outcome"] = "Killed by enemy"
                else:
                    row["outcome"] = "Interrupted"
                active = None
            if owner == facts.side and unit in targets:
                active = unit
                row = dict(tag=tag, tick=tick, end=None, target=targets[unit][0], outcome="Unresolved")
                rows.append(row)
    return sorted(rows, key=lambda r: (r["tick"], r["tag"]))


def brood_morphs(facts):
    """Count completed escorts and opposing capital ships at the end of each morph loop."""
    capital = {"Carrier", "Tempest", "Battlecruiser"}
    changes = defaultdict(Counter)
    starts = defaultdict(list)

    def tracked(owner, unit):
        return (owner == facts.side and unit == "Corruptor") or (
            owner == 3 - facts.side and unit in capital
        )

    for tag, events in facts.history.items():
        if tag in facts.illusions:
            continue
        previous = None
        for tick, owner, unit in events:
            if previous:
                changes[tick][previous] -= 1
                if (
                    previous == "Corruptor"
                    and owner == facts.side
                    and unit == "BroodLordCocoon"
                ):
                    starts[tick].append(tag)
            previous = unit if tracked(owner, unit) else None
            if previous:
                changes[tick][previous] += 1

    live = Counter()
    for tick in sorted(changes):
        live.update(changes[tick])
        if tick in starts:
            yield {
                "tick": tick,
                "tags": sorted(starts[tick]),
                "remaining": live["Corruptor"],
                "enemy": {u: live[u] for u in sorted(capital) if live[u]},
            }


def bursts(deaths):
    """Find disjoint ten-second windows with at least five worker kills."""
    i = 0
    while i + 4 < len(deaths):
        tick = deaths[i][0]
        if deaths[i + 4][0] > tick + WINDOW:
            i += 1
            continue
        victims = {}
        while i < len(deaths) and deaths[i][0] <= tick + WINDOW:
            victims[deaths[i][1]] = deaths[i][0]
            i += 1
        yield tick, deaths[i - 1][0], victims


def describe(event):
    ability = event.get("m_abil")
    name = "Smart"
    if ability:
        code = f"{ability['m_abilLink']}:{ability['m_abilCmdIndex']}"
        name = {"42:0": "Move", "45:0": "Attack"}.get(code, code)
    data = event["m_data"]
    if "TargetPoint" in data:
        p = data["TargetPoint"]
        target = f"({p['x'] / 4096:.2f}, {p['y'] / 4096:.2f})"
    elif "TargetUnit" in data:
        target = f"Unit {data['TargetUnit']['m_tag']}"
    else:
        target = "No target"
    return name, target


def selected_orders(events, user, camera):
    """Decode selected orders and retain the user's camera centers in one pass."""
    # None means unknown. A known empty selection can still accept additions.
    selected = None
    selection_tick = None
    for event in expand_commands(events):
        tick = event["_gameloop"]
        if (event.get("_userid") or {}).get("m_userId") != user:
            continue
        kind = event["_event"].rsplit(".", 1)[-1]
        if kind == "SCameraUpdateEvent" and event.get("m_target"):
            point = event["m_target"]
            if camera and camera[-1][0] == tick:
                camera.pop()
            camera.append((tick, point["x"] / 256, point["y"] / 256))
        elif kind == "SSelectionDeltaEvent" and event["m_controlGroupId"] == 10:
            selection_tick = tick
            delta = event["m_delta"]
            mask = delta["m_removeMask"]
            if mask == {"ZeroIndices": []}:
                selected = set(delta["m_addUnitTags"])
            elif selected is not None and mask in ({"None": None}, {"OneIndices": []}):
                # Preserve previously yielded selections as the group grows.
                selected = selected.union(delta["m_addUnitTags"])
            else:
                # Indexed removals require exact subgroup ordering.
                selected = None
        elif kind in ("SControlGroupUpdateEvent", "SCommandManagerResetEvent"):
            selected = None
        elif event["_event"] == COMMAND and tick == selection_tick and selected:
            yield tick, selected, event


def construction_retries(attempts, facts):
    """Only the latest build request per killed SCV can count at a site."""
    sites = defaultdict(list)
    for tag, (tick, x, y, death) in attempts.items():
        if any(
            tick <= start <= death and abs(x - bx) <= 1 and abs(y - by) <= 1
            for start, bx, by in facts.bunkers
        ):
            continue
        sites[x, y].append({"tag": tag, "tick": tick, "death": death})
    return [
        {"x": x, "y": y, "attempts": sorted(rows, key=lambda r: r["tick"])}
        for (x, y), rows in sites.items()
        if len(rows) > 1
    ]


def changed_destinations(orders):
    """Compare successive recorded point Moves for the same worker tags."""
    last = {}
    changes = []
    for order in orders:
        if order["ability"] != "Move" or not order["target"].startswith("("):
            continue
        current = order["tick"], order["target"]
        groups = defaultdict(list)
        for tag in order["victim_tags"]:
            previous = last.get(tag)
            if previous and previous[1] != current[1]:
                groups[previous].append(tag)
            last[tag] = current
        for (tick, target), tags in groups.items():
            changes.append(
                {
                    "from_tick": tick,
                    "from_target": target,
                    "tick": current[0],
                    "target": current[1],
                    "tags": tags,
                }
            )
    return changes


# Keep the follow-up horizon aligned with the dashboard's economy periods.
FOLLOW_UP = round(30 * FPS)
GATHER = {"SCV": (119, 0), "Probe": (120, 0), "Drone": (184, 0)}


def camera_window(camera, target, start, end):
    """Hold the last center across loops. Before the first center, view is unknown."""
    index = bisect_right(camera, start, key=lambda p: p[0])
    result = {"known_at_start": index > 0, "first": None}
    x, y = target
    for i in range(max(0, index - 1), len(camera)):
        tick, cx, cy = camera[i]
        if tick > end:
            break
        # Match the 23 x 15 tile inset used by human-attention-controller.
        if abs(x - cx) <= 11.5 and abs(y - cy) <= 7.5:
            result["first"] = max(start, tick)
            break
    return result


def worker_group(facts, tick, selected, code, data):
    if code != (42, 0) or "TargetPoint" not in data or len(selected) < WORKER_GROUP_SIZE:
        return None
    workers = set()
    for tag in selected - facts.illusions:
        owner, unit = facts.unit_at(tag, tick)
        if owner == facts.side and unit in WORKERS:
            workers.add(tag)
    if len(workers) >= WORKER_GROUP_SIZE:
        point = data["TargetPoint"]
        return workers, [point["x"] / 4096, point["y"] / 4096]


class WorkerMoves:
    """Track each surviving worker once per group Move until Gather or timeout."""

    def __init__(self, facts):
        self.facts = facts
        self.moves = []
        self.waiting = {}

    def observe(self, tick, selected, code, data, group):
        facts = self.facts
        if group:
            workers, target = group
            if tick + FOLLOW_UP > facts.last_tick:
                return
            row = {
                "tick": tick,
                "target": target,
                "workers": len(workers),
                "gather": {},
                "waiting": [],
            }
            for tag in sorted(workers):
                previous = self.waiting.get(tag)
                if previous and tick <= previous["tick"] + FOLLOW_UP:
                    continue
                owner, unit = facts.unit_at(tag, tick + FOLLOW_UP)
                if owner == facts.side and unit in WORKERS:
                    row["waiting"].append(tag)
                    self.waiting[tag] = row
            if row["waiting"]:
                self.moves.append(row)
        elif (
            self.waiting
            and "TargetUnit" in data
            and (code == (None, None) or code in GATHER.values())
        ):
            owner, target = facts.unit_at(data["TargetUnit"]["m_tag"], tick)
            mineral = owner == 0 and "MineralField" in target
            gas = owner == facts.side and target in {
                "Extractor",
                "Assimilator",
                "Refinery",
                "ExtractorRich",
                "AssimilatorRich",
                "RefineryRich",
            }
            if not (mineral or gas):
                return
            for tag in selected & self.waiting.keys():
                row = self.waiting[tag]
                player, unit = facts.unit_at(tag, tick)
                if player != facts.side or unit not in WORKERS:
                    continue
                if code != (None, None) and code != GATHER.get(unit):
                    continue
                del self.waiting[tag]
                if tick <= row["tick"] + FOLLOW_UP:
                    row["waiting"].remove(tag)
                    row["gather"][tag] = tick


# Replay ability links differ from raw action IDs. Keep the scope to
# verified command families and cross-check every selected producer.
TRAIN_PRODUCERS = {159: "Barracks", 193: "Larva"}
TRAIN_PRODUCTS = {(159, 0): "Marine", (193, 0): "Drone", (193, 9): "Roach"}


def larva_starts(facts):
    """Count observed Larva to Egg transitions independently of selection events."""
    starts = defaultdict(set)
    for tag, events in facts.history.items():
        if tag in facts.illusions:
            continue
        was_larva = False
        for tick, owner, unit in events:
            if was_larva and owner == facts.side and unit == "Egg":
                starts[tick].add(tag)
            was_larva = owner == facts.side and unit == "Larva"
    return [{"tick": tick, "tags": sorted(starts[tick])} for tick in sorted(starts)]


def training_selection(facts, tick, selected, code):
    producer = TRAIN_PRODUCERS.get(code[0])
    if not producer or not selected or code[1] is None:
        return None
    # The tracker can turn a Larva into an Egg on the command loop.
    if any(facts.unit_at(t, tick - 1) != (facts.side, producer) for t in selected):
        return None
    return {
        "tick": tick,
        "producer": producer,
        "product": TRAIN_PRODUCTS.get(code),
        "ability": list(code),
        "tags": sorted(selected),
    }


class GroupMoves:
    """Flag repeated destinations in observed orders, independent of pathing."""

    def __init__(self, facts):
        self.facts = facts
        self.history = defaultdict(lambda: deque(maxlen=3))
        self.rows = []

    def observe(self, tick, selected, code, data):
        point = data.get("TargetPoint") if code == (42, 0) else None
        groups = defaultdict(dict)
        for tag in selected:
            owner, name = self.facts.unit_at(tag, tick - 1)
            if (not point or owner != self.facts.side or not name
                    or name in WORKERS or tag in self.facts.illusions):
                self.history.pop(tag, None)
                continue
            recent = self.history[tag]
            recent.append((tick, (point["x"] / 4096, point["y"] / 4096)))
            if len(recent) < 3:
                continue
            (first, a), (middle, b), (_, c) = recent
            # A review filter. These distances do not set gameplay thresholds.
            if (first < middle < tick and tick - first <= 2 * FPS
                    and math.dist(a, c) <= 2 and min(math.dist(a, b), math.dist(b, c)) >= 12):
                groups[tuple(recent)][tag] = name
        for orders, members in groups.items():
            if len(members) >= 4:
                self.rows.append(dict(
                    orders=orders, tags=sorted(members), units=Counter(members.values()),
                    lost=sorted(tag for tag in members
                                if tick < self.facts.enemy_kills.get(tag, 0) <= tick + WINDOW),
                ))


def attach_move_losses(rows, facts, positions):
    """Compare each casualty with its last group Move, once per full tag."""
    if not any("worker_target" in o for row in rows for o in row["orders"]):
        return
    samples = defaultdict(list)
    for tick, side, unit, x, y, index in positions:
        if side == facts.side and unit in WORKERS:
            samples[index].append((tick, unit, x, y))
    deaths = {tag: tick for tick, tag in facts.deaths}
    for burst in rows:
        latest = {}
        for order in burst["orders"]:
            for tag in order["victim_tags"]:
                if "worker_target" in order and tag not in facts.illusions:
                    owner, unit = facts.unit_at(tag, order["tick"])
                    if owner != facts.side or unit not in WORKERS:
                        continue
                    latest[tag] = dict(tag=tag, move=order["tick"], target=order["worker_target"])
                elif tag in latest:
                    latest[tag].setdefault("next_order", order["tick"])
        if not latest:
            continue
        losses = []
        for tag, record in latest.items():
            death = deaths[tag]
            at = facts.death_points.get(tag)
            record.update(death=death, at=at)
            losses.append(record)
            if at is None:
                continue
            distance = math.dist(record["target"], at)
            record["distance"] = round(distance, 1)
            if "next_order" in record:
                continue
            # Position events use recyclable indices. Limit comparisons to
            # the same worker's lifetime, after the Move and before death.
            points = [
                (tick, [x, y])
                for tick, unit, x, y in samples.get(facts.indices.get(tag), ())
                if record["move"] < tick < death and facts.unit_at(tag, tick) == (facts.side, unit)
            ]
            if not points:
                continue
            tick, point = min(points)
            initial = math.dist(record["target"], point)
            record["sample"] = dict(tick=tick, at=point, distance=round(initial, 1))
            # Integer tracker coordinates at both ends can obscure small changes.
            if death - tick >= FPS:
                delta = distance - initial
                record["change"] = "Closer" if delta < -2 else "Farther" if delta > 2 else "Little change"
        burst["move_losses"] = sorted(losses, key=lambda r: (r["death"], r["tag"]))


def repair_groups(by_target, facts):
    """Merge overlapping ten-second windows of group Repair selections per target."""
    groups = []
    for target, orders in by_target.items():
        # The same worker can appear on several commands. Remove its tag
        # only after its last selection leaves the rolling window.
        counts = Counter()
        first = 0
        spans = []
        for i, (tick, _, tags) in enumerate(orders):
            counts.update(tags)
            while orders[first][0] < tick - WINDOW:
                for tag in orders[first][2]:
                    counts[tag] -= 1
                    if not counts[tag]:
                        del counts[tag]
                first += 1
            if len(counts) < WORKER_GROUP_SIZE:
                continue
            if spans and first <= spans[-1][1]:
                start, _, peak = spans.pop()
                spans.append((start, i, max(peak, len(counts))))
            else:
                spans.append((first, i, len(counts)))

        for start, end, peak in spans:
            batches = orders[start:end + 1]
            lost = {
                tag: death
                for tick, _, tags in batches
                for tag in tags
                if (death := facts.enemy_kills.get(tag)) is not None
                and tick < death <= tick + WINDOW
            }
            groups.append(dict(target=target, orders=batches, peak=peak, lost=lost))
    return sorted(groups, key=lambda g: g["orders"][0][0])


def collect(events, user, facts, positions=()):
    windows = list(bursts(facts.deaths))
    rows = [
        {"tick": tick, "end": end, "workers": len(tags), "orders": []}
        for tick, end, tags in windows
    ]
    # An isolated earlier death may begin the window. Include orders issued
    # during it only for workers that were still alive on that loop.
    victims = {
        tag: (i, death)
        for i, (_, _, tags) in enumerate(windows)
        for tag, death in tags.items()
    }
    killed = {tag: tick for tick, tag in facts.deaths}
    attacks, attempts, air_focus = [], {}, []
    trains = []
    repairs = defaultdict(list)
    reversals = GroupMoves(facts)
    transfers = WorkerMoves(facts)
    camera = []
    # A killed unit leaves its selection without an indexed removal.
    # Preserve same-loop tags because tracker and command order is unknown.
    died = {
        tag: history[-1][0] for tag, history in facts.history.items()
        if history and history[-1][1:] == (None, None)
    }
    for tick, selected, event in selected_orders(events, user, camera):
        selected = {tag for tag in selected if died.get(tag, tick) >= tick}
        if not selected:
            continue
        ability = event.get("m_abil") or {}
        code = ability.get("m_abilLink"), ability.get("m_abilCmdIndex")
        data = event.get("m_data") or {}
        if "None" in data:
            train = training_selection(facts, tick, selected, code)
            if train:
                trains.append(train)
        reversals.observe(tick, selected, code, data)
        group = worker_group(facts, tick, selected, code, data)
        transfers.observe(tick, selected, code, data, group)
        # Replay ability links differ from the SC2 API ability IDs. Only
        # explicit Repair orders give evidence of the selected repair crew.
        if code == (128, 0) and "TargetUnit" in data:
            target = data["TargetUnit"]["m_tag"]
            owner, unit = facts.unit_at(target, tick)
            if owner == facts.side and target not in facts.illusions:
                tags = sorted(
                    tag for tag in selected - facts.illusions
                    if facts.unit_at(tag, tick) == (facts.side, "SCV")
                )
                if tags:
                    repairs[target].append((tick, unit, tags))
        elif code == (45, 0) and "TargetUnit" in data:
            tag = data["TargetUnit"]["m_tag"]
            owner, target = facts.unit_at(tag, tick)
            if owner == 3 - facts.side and target in GROUND_TARGETS:
                shooters = defaultdict(list)
                for unit_tag in sorted(selected):
                    player, unit = facts.unit_at(unit_tag, tick)
                    if player == facts.side and unit in AIR_ONLY:
                        shooters[unit].append(unit_tag)
                if shooters:
                    air_focus.append(
                        {
                            "tick": tick,
                            "target": target,
                            "tag": tag,
                            "selected": len(selected),
                            "shooters": dict(shooters),
                        }
                    )
            if owner == 0 and target.startswith(
                ("Collapsible", "Destructible", "Rock", "Debris")
            ):
                tags = sorted(
                    t
                    for t in selected
                    if facts.unit_at(t, tick) == (facts.side, "Baneling")
                )
                if tags:
                    attacks.append(
                        {"tick": tick, "target": target, "tag": tag, "banelings": tags}
                    )
        elif code == (129, 6) and "TargetPoint" in data:
            point = data["TargetPoint"]
            for tag in selected & killed.keys():
                if tick < killed[tag] <= tick + round(45 * FPS) and facts.unit_at(
                    tag, tick
                ) == (facts.side, "SCV"):
                    attempts[tag] = (
                        tick,
                        point["x"] / 4096,
                        point["y"] / 4096,
                        killed[tag],
                    )
        if victims:
            hits = defaultdict(list)
            for tag in selected & victims.keys():
                i, death = victims[tag]
                if death - WINDOW <= tick < death:
                    hits[i].append(tag)
            for i, tags in hits.items():
                ability, target = describe(event)
                rows[i]["orders"].append(
                    {
                        **({"worker_target": group[1]} if group else {}),
                        "tick": tick,
                        "ability": ability,
                        "target": target,
                        "selected": len(selected),
                        "victims": len(tags),
                        "victim_tags": sorted(tags),
                    }
                )
    for row in rows:
        row["redirects"] = changed_destinations(row["orders"])
    attach_move_losses(rows, facts, positions)
    for move in transfers.moves:
        start, target = move["tick"], move["target"]
        end = start + FOLLOW_UP
        move["camera"] = camera_window(camera, target, start, end)
        move["camera_after_10s"] = camera_window(
            camera, target, start + round(10 * FPS), end
        )
        move["first_resource"] = min(move["gather"].values(), default=None)
    return OrderEvidence(
        rows,
        attacks,
        construction_retries(attempts, facts),
        air_focus,
        list(brood_morphs(facts)),
        transfers.moves,
        trains,
        reversals.rows,
        combat_morphs(facts),
        larva_starts(facts),
        repair_groups(repairs, facts),
    )


class WorkerEvidenceMismatch(ReplayCueError):
    """The tracker used for selections disagrees with the imported timeline."""


def verify_worker_deaths(facts, expected_ticks):
    if [tick for tick, _ in facts.deaths] != expected_ticks:
        raise WorkerEvidenceMismatch("Worker death loops disagree")


def attach_directions(rows, facts, positions):
    """Compare orders from one sampled origin. Never infer a unit trajectory."""
    if not rows:
        return
    samples = defaultdict(list)
    for tick, side, _, x, y, index in positions:
        if side == facts.side:
            samples[index].append((tick, x, y))
    for row in rows:
        orders = row["orders"]
        end = orders[-1][0]
        groups = defaultdict(dict)
        for tag in row["tags"]:
            points = samples.get(facts.indices.get(tag), ())
            if not points:
                continue
            start = max(facts.history[tag][0][0], orders[1][0] - round(3 * FPS))
            i = bisect_right(points, (end, math.inf))
            while i and points[i - 1][0] >= start:
                i -= 1
                tick, x, y = points[i]
                if facts.unit_at(tag, tick)[0] == facts.side:
                    groups[tick][tag] = (x, y)
        if not groups:
            continue
        tick = max(groups, key=lambda t: (len(groups[t]), t))
        seen = groups[tick]
        if len(seen) < 3:
            continue
        x, y = (sum(axis) / len(seen) for axis in zip(*seen.values()))
        vectors = [(a - x, b - y) for _, (a, b) in orders]
        # A target within the tracker cell has no reliable bearing.
        if min(math.hypot(*v) for v in vectors) < 1:
            continue
        angles = [
            math.degrees(math.atan2(abs(a * d - b * c), a * c + b * d))
            for (a, b), (c, d) in zip(vectors, vectors[1:])
        ]
        row["sample"] = dict(tick=tick, count=len(seen), center=[round(x, 1), round(y, 1)],
                             angles=[round(a, 1) for a in angles], opposed=min(angles) > 90 and len(seen) * 2 >= len(row["tags"]))


def review_orders(path, side, expected_ticks, positions=()):
    arena_libs = str(Path.home() / "sc2-local-arena/pylibs")
    if arena_libs not in sys.path:
        sys.path.append(arena_libs)
    with _streams(path) as (archive, _, protocol):
        tracker = archive.read_file("replay.tracker.events")
        if not tracker:
            raise ReplayCueError("Missing tracker stream")
        user, facts = read_tracker(
            protocol.decode_replay_tracker_events(tracker), side, protocol.unit_tag
        )
        verify_worker_deaths(facts, expected_ticks)
        game = archive.read_file("replay.game.events")
        if not game:
            raise ReplayCueError("Missing command stream")
        evidence = collect(protocol.decode_replay_game_events(game), user, facts, positions)
        attach_directions(evidence.reversals, facts, positions)
        return evidence
