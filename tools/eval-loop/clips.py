"""Select highlight cues from archived replay tracker events without opening SC2."""

from __future__ import annotations

import importlib.util
import sys
from contextlib import contextmanager
from dataclasses import dataclass
from functools import cache
from pathlib import Path

PYLIBS = Path(__file__).resolve().parents[1] / "pylibs"
EARLY_WORKER_LOOP = 6720  # Five minutes on the local arena game clock.
CLASH_WINDOW = 448
CLASH_RADIUS_SQUARED = 20**2
RENDERER_BUILD = 75689
WORKERS = frozenset({"Drone", "DroneBurrowed", "Probe", "SCV"})

# Weights and exclusions from tools/iteration-loop/render-replay-clips.py.
# Approximate unit values for s2protocol clash-window scoring (by SC2 internal unit name)
UNIT_NAME_VALUE: dict[str, float] = {
    "Marine": 50,
    "Reaper": 100,
    "Marauder": 125,
    "Ghost": 275,
    "Hellion": 100,
    "HellionTank": 100,
    "WidowMine": 100,
    "WidowMineBurrowed": 100,
    "SiegeTank": 275,
    "SiegeTankSieged": 275,
    "Cyclone": 250,
    "Thor": 500,
    "ThorAP": 500,
    "VikingFighter": 225,
    "VikingAssault": 225,
    "Medivac": 200,
    "Liberator": 300,
    "LiberatorAG": 300,
    "Banshee": 250,
    "Raven": 300,
    "Battlecruiser": 700,
    "SCV": 50,
    "Zealot": 100,
    "Stalker": 175,
    "Sentry": 150,
    "Adept": 125,
    "HighTemplar": 200,
    "DarkTemplar": 250,
    "Archon": 350,
    "Immortal": 375,
    "Colossus": 500,
    "Disruptor": 300,
    "Observer": 100,
    "WarpPrism": 250,
    "WarpPrismPhasing": 250,
    "Phoenix": 250,
    "Oracle": 300,
    "VoidRay": 400,
    "Carrier": 600,
    "Tempest": 425,
    "Mothership": 800,
    "Probe": 50,
    "Zergling": 25,
    "Baneling": 75,
    "Roach": 100,
    "Ravager": 200,
    "Hydralisk": 150,
    "LurkerMP": 300,
    "LurkerMPBurrowed": 300,
    "Infestor": 250,
    "SwarmHostMP": 175,
    "Ultralisk": 500,
    "Queen": 150,
    "Mutalisk": 200,
    "Corruptor": 250,
    "Viper": 300,
    "BroodLord": 550,
    "Overlord": 100,
    "Overseer": 200,
    "Drone": 50,
    # Key structures (lower weight than combat units so pure mop-up loses to real army fights)
    "Nexus": 250,
    "CommandCenter": 250,
    "OrbitalCommand": 300,
    "PlanetaryFortress": 350,
    "Hatchery": 200,
    "Lair": 250,
    "Hive": 300,
    "Bunker": 100,
    "PhotonCannon": 125,
    "SpineCrawler": 100,
    "SporeCrawler": 75,
    "ShieldBattery": 100,
    "MissileTurret": 100,
}

NON_COMBAT_UNIT_NAMES = frozenset(
    {
        "Larva",
        "Egg",
        "BanelingCocoon",
        "RavagerCocoon",
        "LurkerMPEgg",
        "BroodLordCocoon",
        "Broodling",
        "BroodlingEscort",
        "Interceptor",
        "LocustMP",
        "LocustMPFlying",
        "CreepTumor",
        "CreepTumorBurrowed",
        "CreepTumorQueen",
        "MULE",
        "Changeling",
        "ChangelingZealot",
        "ChangelingMarineShield",
        "ChangelingMarine",
        "ChangelingZergling",
        "AdeptPhaseShift",
        "DisruptorPhased",
        "AutoTurret",
        "KD8Charge",
        "ForceField",
    }
)


class ReplayCueError(ValueError):
    """The replay or its tracker protocol could not be read."""


@dataclass(frozen=True)
class _Death:
    loop: int
    owner: int
    killer: int
    unit: str
    x: float
    y: float

    @property
    def value(self) -> float:
        return UNIT_NAME_VALUE.get(self.unit, 40.0)


@cache
def _protocol(path: Path):
    # The bundled versions package imports imp, which was removed in Python 3.12.
    spec = importlib.util.spec_from_file_location(path.stem, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@contextmanager
def _streams(path: Path):
    if PYLIBS.is_dir() and str(PYLIBS) not in sys.path:
        sys.path.append(str(PYLIBS))
    import mpyq
    import s2protocol

    versions = Path(s2protocol.__file__).parent / "versions"
    header_protocol = _protocol(max(versions.glob("protocol[0-9]*.py")))
    with path.open("rb") as stream:
        archive = mpyq.MPQArchive(stream)
        header = header_protocol.decode_replay_header(
            archive.header["user_data_header"]["content"]
        )
        build = header["m_version"]["m_baseBuild"]
        yield archive, header, _protocol(protocol_path(versions, build))


def protocol_path(versions: Path, build: int) -> Path:
    exact = versions / f"protocol{build:05d}.py"
    if exact.is_file():
        return exact
    # Explicit compatibility only. 92138 matches 92174 (same Patch 5.0.12 schema;
    # verified identical tracker + game event decoding on ESL Spring Regionals 2024).
    compatible_92174 = versions / "protocol92174.py"
    if build == 92138 and compatible_92174.is_file():
        return compatible_92174
    # 93333, 95248 and 95299 ship identical schemas. For 94137 and 95841, 45,464
    # SCmdEvents from 19 games matched sc2reader 1.9.0 by loop, user, ability link
    # and index using 95299.
    compatible = versions / "protocol95299.py"
    if build in (94137, 95841) and compatible.is_file():
        return compatible
    raise ReplayCueError(f"No tracker protocol for replay base build {build}")


def _decode(path: Path) -> tuple[int, int, list[_Death]]:
    with _streams(path) as (archive, header, protocol):
        tracker = archive.read_file("replay.tracker.events")
        if not tracker:
            raise ReplayCueError("Replay has no tracker events")
        total = header["m_elapsedGameLoops"]
        events = protocol.decode_replay_tracker_events(tracker)
        return header["m_version"]["m_baseBuild"], total, _deaths(events, total)


def missing_commands(setup, events):
    """Match replay users to competitors before looking for actual orders."""
    players = {}
    for event in setup:
        if event["_gameloop"] > 0:
            break
        if event["_event"].endswith(".SPlayerSetupEvent"):
            uid, pid = event.get("m_userId"), event.get("m_playerId")
            if type(uid) is int and pid in (1, 2):
                players[uid] = pid
    if len(players) != 2 or set(players.values()) != {1, 2}:
        raise ReplayCueError("Could not map both players to replay users")
    missing = {1, 2}
    for event in events:
        if event["_event"].endswith(".SCmdEvent"):
            missing.discard(players.get(event["_userid"]["m_userId"]))
            if not missing:
                break
    return sorted(missing)


def check_commands(path):
    with _streams(path) as (archive, _, protocol):
        tracker = archive.read_file("replay.tracker.events")
        game = archive.read_file("replay.game.events")
        if not tracker or not game:
            raise ReplayCueError("Missing command or tracker stream")
        return missing_commands(
            protocol.decode_replay_tracker_events(tracker),
            protocol.decode_replay_game_events(game),
        )


def hallucinated(event):
    """Only use explicit creator evidence. A missing Stargate proves nothing."""
    ability = event.get("m_creatorAbilityName")
    if isinstance(ability, bytes):
        ability = ability.decode("ascii", errors="replace")
    return isinstance(ability, str) and ability.lower().startswith("hallucination")


def _deaths(events, total: int) -> list[_Death]:
    illusions = set()
    units = {}
    deaths = []
    for event in events:
        kind = event["_event"].rsplit(".", 1)[-1]
        if kind not in {
            "SUnitBornEvent",
            "SUnitInitEvent",
            "SUnitTypeChangeEvent",
            "SUnitOwnerChangeEvent",
            "SUnitDiedEvent",
        }:
            continue
        tag = (event["m_unitTagIndex"], event["m_unitTagRecycle"])
        if kind == "SUnitBornEvent" and hallucinated(event):
            illusions.add(tag)
        if tag in illusions:
            if kind == "SUnitDiedEvent":
                illusions.remove(tag)
            continue
        name, owner = units.get(tag, ("", 0))
        if kind == "SUnitDiedEvent":
            units.pop(tag, None)
            killer = event.get("m_killerPlayerId")
            loop = event["_gameloop"]
            x, y = event.get("m_x"), event.get("m_y")
            if (
                name
                and name not in NON_COMBAT_UNIT_NAMES
                and owner in (1, 2)
                and killer in (1, 2)
                and killer != owner
                and 0 <= loop <= total
                and x is not None
                and y is not None
            ):
                deaths.append(_Death(loop, owner, killer, name, x, y))
            continue
        raw_name = event.get("m_unitTypeName", name)
        name = (
            raw_name.decode("utf-8", errors="replace")
            if isinstance(raw_name, bytes)
            else raw_name
        )
        owner = event.get("m_controlPlayerId", owner)
        units[tag] = (name, owner)
    return deaths


def _main_clash(deaths: list[_Death], total: int) -> list[_Death]:
    # The renderer's scored time window and densest spatial cluster, excluding
    # isolated deaths and raids with only worker casualties.
    best_score, best = 0.0, []
    right = 0
    for left, first in enumerate(deaths):
        while right < len(deaths) and deaths[right].loop <= first.loop + CLASH_WINDOW:
            right += 1
        window = deaths[left:right]
        p1 = sum(death.value for death in window if death.owner == 1)
        p2 = sum(death.value for death in window if death.owner == 2)
        bonus = 1.35 if min(p1, p2) >= 100 else 1.0
        late_penalty = (
            0.82
            if total > 2000 and first.loop > total - 260 and max(p1, p2) < 100
            else 1.0
        )
        score = (p1 + p2) * bonus * late_penalty
        if score <= best_score:
            continue
        for anchor in window:
            cluster = [
                death
                for death in window
                if (death.x - anchor.x) ** 2 + (death.y - anchor.y) ** 2
                <= CLASH_RADIUS_SQUARED
            ]
            if len(cluster) < 2 or all(death.unit in WORKERS for death in cluster):
                continue
            cluster_score = sum(death.value for death in cluster) * bonus * late_penalty
            if cluster_score > best_score:
                best_score, best = cluster_score, cluster
    return best


def _cue(
    path: Path,
    build: int,
    total: int,
    kind: str,
    title: str,
    description: str,
    events: list[_Death],
    lead: int,
    tail: int,
) -> dict:
    start = max(0, events[0].loop - lead)
    end = min(total, events[-1].loop + tail)
    focus = (events[0].loop + events[-1].loop) // 2
    weight = sum(death.value for death in events)
    render_args = []
    if build == RENDERER_BUILD:
        # These are the CLI's timing flags. Its ad-hoc mode chooses its own
        # camera focus, so callers needing exact camera cues need the renderer API.
        step = 3
        render_args = [
            "--replay",
            str(path),
            "--start-loop",
            str(start),
            "--title",
            title,
            "--step",
            str(step),
            "--frames",
            str((end - start) // step + 1),
        ]
    return {
        "kind": kind,
        "start_loop": start,
        "end_loop": end,
        "focus_loop": focus,
        "x": round(sum(death.x * death.value for death in events) / weight, 1),
        "y": round(sum(death.y * death.value for death in events) / weight, 1),
        "description": description,
        "render_args": render_args,
    }


def cues(path: str | Path) -> list[dict]:
    """Return observed worker loss and clash cues, in that order when present.

    Both players are eligible. An empty list means no qualifying events.
    ReplayCueError indicates a missing file, dependencies, or usable tracker data.
    Renderer CLI arguments, when available, need a caller-supplied --out-dir.
    """
    replay = Path(path).expanduser().resolve()
    try:
        build, total, deaths = _decode(replay)
    except ReplayCueError:
        raise
    except Exception as exc:
        raise ReplayCueError(f"Could not decode {replay.name}: {exc}") from exc

    highlights = []
    worker = next(
        (d for d in deaths if d.loop <= EARLY_WORKER_LOOP and d.unit in WORKERS), None
    )
    if worker is not None:
        label = "Drone" if worker.unit == "DroneBurrowed" else worker.unit
        highlights.append(
            _cue(
                replay,
                build,
                total,
                "early_worker_loss",
                "Early worker loss",
                f"Player {worker.killer} killed player {worker.owner}'s {label}.",
                [worker],
                lead=112,
                tail=112,
            )
        )
    clash = _main_clash(deaths, total)
    if clash:
        highlights.append(
            _cue(
                replay,
                build,
                total,
                "main_clash",
                "Main clash",
                f"{len(clash)} units or structures were destroyed near the clash.",
                clash,
                lead=180,
                tail=112,
            )
        )
    return highlights
