"""Export attributable SC2 macro mechanics and caster exposure as replay JSONL."""

import argparse
import json
import sys
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from functools import partial
from itertools import groupby, takewhile
from pathlib import Path

from clips import ReplayCueError, _streams, hallucinated
from maxout_production import STOP
from maxout_targets import load_quiet
from native_opening import sha256
from play_review import FPS, _replay_tools, clean, played_year
from spell_timeline import ability_catalog, command_rows, tag, tracker_facts

# Use only corpus/arena builds covered by the ability-link catalog and a
# compatible game-events decoder. Other builds can still supply tracker facts.
COMMAND_BUILDS = {75689, 91115, 92174, 92440, 93333, 94137, 95841}
MECHANICS = {
    "Chrono Boost": "chrono",
    "Calldown MULE": "mule",
    "Scanner Sweep": "scan",
    "Inject Larva": "inject",
}
HALLS = {"Hatchery", "Lair", "Hive"}
TUMORS = {"CreepTumorQueen": "tumor", "CreepTumor": "tumor_spread"}
CASTER_TYPES = {
    "Queen": "queen",
    "QueenBurrowed": "queen",
    **dict.fromkeys(HALLS, "hatchery"),
    "Nexus": "nexus",
    "OrbitalCommand": "orbital",
    "CreepTumorBurrowed": "active_tumor",
}
CASTERS = tuple(sorted(set(CASTER_TYPES.values())))
RACES = {"Zerg": "Z", "Protoss": "P", "Terran": "T"}
STARTING_HALLS = {"Hatchery": "Zerg", "Nexus": "Protoss", "CommandCenter": "Terran"}
RACE_MECHANICS = {
    "Zerg": {"inject", "tumor", "tumor_spread"},
    "Protoss": {"chrono"},
    "Terran": {"mule", "scan"},
}
CONFIRMATION = {
    "chrono": None,
    "inject": "tracker_larva_burst_with_cast",
    "scan": "tracker_product",
    "mule": "tracker_product",
    "tumor": "tracker_foundation",
    "tumor_spread": "tracker_foundation",
}


def _event(tick, mechanic, status, **evidence):
    return {"tick": tick, "mechanic": mechanic, "status": status, **evidence}


def attempts(commands, facts, build):
    catalog = ability_catalog(build)
    result = {1: [], 2: []}
    for record, _ in command_rows(commands, facts, build):
        ability = record["ability"]
        if ability == "Spawn Creep Tumor":
            # The Queen and recursive tumor actions have separate replay links.
            ability_spec = catalog[tuple(record["code"])]
            mechanic = "tumor" if ability_spec.casters == {"Queen"} else "tumor_spread"
        else:
            mechanic = MECHANICS.get(ability)
        if mechanic is None:
            continue
        side = record["side"]
        if mechanic in {"inject", "chrono"} and record["target_side"] != side:
            continue
        if mechanic == "inject" and record["target_type"] not in HALLS:
            continue
        result[side].append(
            _event(
                record["loop"],
                mechanic,
                "attempt",
                code=record["code"],
                casters=record["casters"],
                target_tag=record["target_tag"],
                target_type=record["target_type"],
                point=record["point"],
            )
        )
    return result


def _inject_effects(larva_ticks, issued):
    """Match three larvae four loops apart on a cast's own Hatchery tag.

    Natural larvae do not form that pattern. The narrow observed delay window
    intentionally leaves queued or hard-to-attribute casts unconfirmed.
    """
    by_target = defaultdict(list)
    for order in issued:
        if order["mechanic"] == "inject" and order["target_tag"] is not None:
            by_target[order["target_tag"]].append(order["tick"])
    for target, ticks in larva_ticks.items():
        recent = set(ticks)
        used = set()
        for tick in sorted(recent):
            burst = {tick, tick + 4, tick + 8}
            if not burst <= recent or burst & used:
                continue
            casts = [cast for cast in by_target[target] if 630 <= tick - cast <= 672]
            if len(casts) == 1:
                used.update(burst)
                yield _event(
                    tick + 8,
                    "inject",
                    "confirmed",
                    target_tag=target,
                    cast_tick=casts[0],
                    evidence=CONFIRMATION["inject"],
                )


def confirmations(tracker_events, facts, issued):
    output = {1: [], 2: []}
    larva = {1: defaultdict(list), 2: defaultdict(list)}
    products = set()
    for event in tracker_events:
        kind = event["_event"].rsplit(".", 1)[-1]
        if kind not in {"SUnitBornEvent", "SUnitInitEvent"} or hallucinated(event):
            continue
        tick, side = event["_gameloop"], event["m_controlPlayerId"]
        if side not in output or tick == 0:
            continue
        name = clean(event["m_unitTypeName"])
        unit, creator = tag(event), tag(event, "m_creatorUnit")
        created = event.get("m_creatorAbilityName")
        creator_side, caster = facts.at(creator, tick)
        if creator_side is None:
            creator_side, caster = facts.at(creator, tick - 1)
        if (
            name == "Larva"
            and kind == "SUnitBornEvent"
            and creator_side == side
            and caster in HALLS
        ):
            larva[side][creator].append(tick)
        mechanic = TUMORS.get(name)
        if mechanic and kind != "SUnitInitEvent":
            continue
        if (
            kind == "SUnitBornEvent"
            and creator_side == side
            and caster == "OrbitalCommand"
        ):
            if name == "MULE" and clean(created) == "CalldownMULE":
                mechanic = "mule"
            elif name == "ScannerSweep" and clean(created) == "ScannerSweep":
                mechanic = "scan"
        if mechanic and unit is not None and unit not in products:
            products.add(unit)
            output[side].append(
                _event(
                    tick,
                    mechanic,
                    "confirmed",
                    unit_tag=unit,
                    caster_tag=creator,
                    point=[event["m_x"], event["m_y"]],
                    evidence=CONFIRMATION[mechanic],
                )
            )
    for side, rows in output.items():
        rows.extend(_inject_effects(larva[side], issued[side]))
    return output


def opportunities(events, through):
    """Integrate completed caster or target presence in game loops.

    Active tumors are burrowed tumor structures, including spent parents.
    Replay tracker does not show energy, cooldowns or the creep footprint.
    """
    units = {}
    counts = {1: Counter(), 2: Counter()}
    totals = {1: Counter(), 2: Counter()}
    output = {1: [], 2: []}
    previous = 0

    def append(side, tick):
        output[side].append(
            {
                "tick": tick,
                "count": {name: counts[side][name] for name in CASTERS},
                "loops": {name: totals[side][name] for name in CASTERS},
            }
        )

    for tick, same_loop in groupby(events, key=lambda e: e["_gameloop"]):
        if tick > through:
            break
        for side in output:
            for name in CASTERS:
                totals[side][name] += counts[side][name] * (tick - previous)
        before = {side: count.copy() for side, count in counts.items()}
        for event in same_loop:
            unit = tag(event)
            if unit is None:
                continue
            kind = event["_event"].rsplit(".", 1)[-1]
            old = units.get(unit)
            if kind in {"SUnitInitEvent", "SUnitBornEvent"}:
                if hallucinated(event):
                    continue
                side = event["m_controlPlayerId"]
                name = clean(event["m_unitTypeName"])
                complete = kind == "SUnitBornEvent"
            elif old is not None:
                side, name, complete = old
                if kind == "SUnitDoneEvent":
                    complete = True
                elif kind == "SUnitTypeChangeEvent":
                    name = clean(event["m_unitTypeName"])
                elif kind == "SUnitOwnerChangeEvent":
                    side = event["m_controlPlayerId"]
                elif kind == "SUnitDiedEvent":
                    side = None
                else:
                    continue
            else:
                continue
            if old and old[0] in counts and old[2] and old[1] in CASTER_TYPES:
                counts[old[0]][CASTER_TYPES[old[1]]] -= 1
            if side is None:
                units.pop(unit, None)
                continue
            units[unit] = side, name, complete
            if side in counts and complete and name in CASTER_TYPES:
                counts[side][CASTER_TYPES[name]] += 1
        for side, rows in output.items():
            if not rows or counts[side] != before[side]:
                append(side, tick)
        previous = tick
    for side, rows in output.items():
        if not rows or rows[-1]["tick"] != through:
            for name in CASTERS:
                totals[side][name] += counts[side][name] * (through - previous)
            append(side, through)
    return output


def _before(events, through):
    return takewhile(lambda event: event["_gameloop"] <= through, events)


def _tracker_data(path):
    tools = _replay_tools()
    archive = tools.StdlibMPQArchive(str(path))
    protocol = tools.StdlibS2Protocol
    header = protocol.decode_replay_header(
        archive.header["user_data_header"]["content"]
    )
    details = archive.read_file("replay.details")
    raw, _ = tools.decode_versioned(details, 0)
    decoded = protocol.decode_replay_details(details)
    players = [p for p in decoded["m_playerList"] if not p["m_observe"]]
    if raw.get(12) != 4 or len(players) != 2:
        raise ValueError(f"{path}: expected a Faster 1v1 replay")
    tracker = archive.read_file("replay.tracker.events")
    if not tracker:
        raise ValueError(f"{path}: missing tracker stream")
    return header, raw, decoded, players, protocol.decode_replay_tracker_events(tracker)


def _command_data(path, facts, build, through):
    if build not in COMMAND_BUILDS:
        return {1: [], 2: []}, "unsupported_ability_or_protocol_build"
    if set(facts.users.values()) != {1, 2} or len(facts.users) != 2:
        return {1: [], 2: []}, "missing_player_setup"
    try:
        with _streams(path) as (archive, header, protocol):
            if header["m_version"]["m_baseBuild"] != build:
                raise ValueError(f"{path}: disagreeing replay build")
            stream = archive.read_file("replay.game.events")
            if not stream:
                return {1: [], 2: []}, "missing_game_events"
            commands = _before(protocol.decode_replay_game_events(stream), through)
            return attempts(commands, facts, build), None
    except ModuleNotFoundError:
        return {1: [], 2: []}, "missing_local_game_event_decoder"
    except ReplayCueError:
        return {1: [], 2: []}, "unsupported_game_event_protocol"
    except Exception as exc:
        if type(exc).__module__ == "s2protocol.decoders":
            return {1: [], 2: []}, "game_event_decode_error"
        raise


def decode(path, *, expected_sha=None, through=None):
    """Return two replay-side measurements using an inclusive loop cutoff."""
    path = Path(path)
    digest = sha256(path)
    if expected_sha is not None and digest != expected_sha:
        raise ValueError(f"{path}: replay hash mismatch")
    header, raw, details, players, stream = _tracker_data(path)
    build = header["m_version"]["m_baseBuild"]
    end = header["m_elapsedGameLoops"]
    through = end if through is None else min(end, through)
    if through <= 0:
        raise ValueError(f"{path}: no playable horizon")
    events = list(_before(stream, through))
    facts = tracker_facts(events)
    issued, command_error = _command_data(path, facts, build, through)
    completed = confirmations(events, facts, issued)
    exposure = opportunities(events, through)
    races = {}
    for side in (1, 2):
        halls = [
            STARTING_HALLS[name]
            for event in events
            if event["_gameloop"] == 0
            and event.get("m_controlPlayerId") == side
            and (name := clean(event.get("m_unitTypeName"))) in STARTING_HALLS
        ]
        if len(halls) != 1:
            raise ValueError(
                f"{path}: missing or ambiguous starting hall for side {side}"
            )
        races[side] = halls[0]
    return [
        {
            "sha": digest,
            "path": str(path),
            "side": side,
            "race": races[side],
            "matchup": f"{RACES[races[side]]}v{RACES[races[3 - side]]}",
            "build": build,
            "year": played_year(raw.get(5)),
            "map": clean(details["m_title"]),
            "end": end,
            "through": through,
            "outcome": {1: "win", 2: "loss", 3: "tie"}.get(
                players[side - 1]["m_result"]
            ),
            "commands_available": command_error is None,
            "command_error": command_error,
            "mechanics_available": sorted(
                RACE_MECHANICS[races[side]]
                if command_error is None
                else RACE_MECHANICS[races[side]] & {"mule", "tumor", "tumor_spread"}
            ),
            "confirmation_methods": CONFIRMATION,
            "events": sorted(
                issued[side] + completed[side], key=lambda event: event["tick"]
            ),
            "opportunities": exposure[side],
        }
        for side in (1, 2)
    ]


def _pro(game, *, through=STOP):
    rows = decode(game["path"], expected_sha=game["sha"], through=through)
    pins = {side["side"]: side for side in game["sides"]}
    if set(pins) != {1, 2} or any(
        row["through"] < STOP
        or row["through"] != min(through, row["end"])
        or row["build"] != game["build"]
        or row["matchup"] != pins[row["side"]]["matchup"]
        or row["year"] != pins[row["side"]]["year"]
        for row in rows
    ):
        raise ValueError(f"{game['path']}: reference build, horizon or side mismatch")
    return [
        dict(
            row,
            split=game["split"],
            cohort=game["cohort"],
            opening_matched=pins[row["side"]]["prefix"],
        )
        for row in rows
    ]


def export_pro(reference, jobs, *, through=STOP):
    games = json.loads(Path(reference).read_bytes())
    if any(g["split"] not in {"train", "validation"} for g in games):
        raise ValueError("invalid frozen professional reference split")
    if len({g["sha"] for g in games}) != len(games):
        raise ValueError("duplicate replay in frozen professional reference")
    # The production manifest already identifies the games with two live
    # tracker samples at five minutes, independent of which sides match a book.
    games = [game for game in games if len(game["sides"]) == 2]
    with ProcessPoolExecutor(max_workers=jobs) as pool:
        for rows in pool.map(partial(_pro, through=through), games, chunksize=8):
            yield from rows


def export_quiet(matrix, label):
    for quiet in load_quiet(matrix):
        rows = decode(quiet["path"], expected_sha=quiet["sha"])
        row = rows[quiet["side"] - 1]
        if row["matchup"] != quiet["matchup"] or row["end"] != quiet["end"]:
            raise ValueError(f"{quiet['path']}: quiet replay identity mismatch")
        yield dict(
            row,
            split="quiet",
            cohort=label,
            id=quiet["id"],
            seed=quiet["seed"],
            book=quiet["book"],
            opening_matched=quiet["context"]["prefix"],
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pro", type=Path)
    parser.add_argument(
        "--pro-minutes",
        type=int,
        default=5,
        help="export through this minute or game end, retaining the five-minute cohort",
    )
    parser.add_argument(
        "--quiet", action="append", nargs=2, default=[], metavar=("LABEL", "MATRIX")
    )
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.pro_minutes < 5:
        parser.error("the professional cohort requires at least five minutes")
    if (args.pro is None and not args.quiet) or args.jobs < 1:
        parser.error(
            "provide a professional reference or quiet matrix and positive jobs"
        )
    pylibs = Path(__file__).resolve().parents[3] / "pylibs"
    if pylibs.is_dir() and str(pylibs) not in sys.path:
        sys.path.append(str(pylibs))
    with args.output.open("x") as target:
        if args.pro is not None:
            for row in export_pro(
                args.pro, args.jobs, through=round(args.pro_minutes * 60 * FPS)
            ):
                target.write(json.dumps(row, separators=(",", ":")) + "\n")
        for label, matrix in args.quiet:
            for row in export_quiet(matrix, label):
                target.write(json.dumps(row, separators=(",", ":")) + "\n")


if __name__ == "__main__":
    main()
