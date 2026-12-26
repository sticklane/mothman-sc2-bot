"""Compare completed field value and committed spending in matched prefix runs."""

import argparse
import json
import re
from collections import Counter, defaultdict
from pathlib import Path

from clips import WORKERS, _streams, hallucinated
from loss_sources import BUILDINGS, FREE, MORPHS, UNITS
from maxout import LOOPS_PER_MINUTE
from maxout_prefix import verify
from maxout_workers import worker_idle
from native_opening import sha256
from play_review import FPS, clean, parse

STOP = 5 * LOOPS_PER_MINUTE
ARMS = ("baseline", "candidate")
HOST_CONTROLS = (
    "batch_waves",
    "cohesion",
    "counterattack",
    "detachment",
    "neural",
    "model_sha256",
)
PASSIVE = {
    "Interceptor",
    "Observer",
    "ObserverSiegeMode",
    "Overlord",
    "OverlordTransport",
    "Overseer",
    "OverseerSiegeMode",
    "Medivac",
    "WarpPrism",
    "WarpPrismPhasing",
}
FIELD = UNITS.keys() - WORKERS - PASSIVE
GROUND = FIELD - {"Phoenix", "Corruptor", "VikingFighter"}
STATIC = {"PhotonCannon", "SpineCrawler", "PlanetaryFortress"}
NONCOMBAT = (
    BUILDINGS.keys() | FREE | MORPHS.keys() | {"Egg", "Cocoon", "ReaperPlaceholder"}
)


def lobby(path, expected_map, host):
    with _streams(path) as (archive, _, protocol):
        state = protocol.decode_replay_initdata(archive.read_file("replay.initData"))[
            "m_syncLobbyState"
        ]
    room = state["m_lobbyState"]
    slots = [slot for slot in room["m_slots"] if slot["m_control"] in (2, 3)]
    slot_fields = ("m_control", "m_teamId", "m_difficulty", "m_aiBuild", "m_handicap")
    if (
        state["m_gameDescription"]["m_mapFileName"] != expected_map.encode()
        or len(slots) != 2
        or slots[host["player_id"] - 1]["m_control"] != 2
        or [slot["m_difficulty"] for slot in slots if slot["m_control"] == 3]
        != [host["difficulty"]]
        or slots[0]["m_teamId"] == slots[1]["m_teamId"]
        or type(room["m_randomSeed"]) is not int
        or (not room["m_isSinglePlayer"] and room["m_randomSeed"] != host["seed"])
    ):
        raise ValueError(
            "replay map, player, opponent difficulty or lobby seed differs"
        )
    # A local game's recorded seed uses a different representation than the host
    # request. Compare the recorded seed directly across otherwise matched arms.
    return [
        room["m_isSinglePlayer"],
        room["m_randomSeed"],
        [[slot[key] for key in slot_fields] for slot in slots],
    ]


def replay_value(path, side, end):
    live = {}
    first = {}
    trained = 0
    stats = None

    def observe(event):
        nonlocal stats, trained
        tick = event["_gameloop"]
        if tick > STOP:
            return
        kind = event["_event"].rsplit(".", 1)[-1]
        tag = event.get("m_unitTagIndex"), event.get("m_unitTagRecycle")
        if kind == "SPlayerStatsEvent" and event["m_playerId"] == side and tick == STOP:
            stats = event["m_stats"]
            return
        elif kind in {"SUnitInitEvent", "SUnitBornEvent"}:
            if hallucinated(event):
                return
            owner, name = event["m_controlPlayerId"], clean(event["m_unitTypeName"])
            live[tag] = (owner, name, kind == "SUnitBornEvent")
        elif tag in live:
            owner, name, done = live[tag]
            if kind == "SUnitDiedEvent":
                del live[tag]
                return
            if kind == "SUnitDoneEvent" and not done:
                live[tag] = (owner, name, True)
            elif kind == "SUnitTypeChangeEvent":
                live[tag] = (owner, clean(event["m_unitTypeName"]), done)
            elif kind == "SUnitOwnerChangeEvent":
                live[tag] = (event["m_controlPlayerId"], name, done)
            else:
                return
        else:
            return
        owner, name, done = live[tag]
        if owner == side and done:
            first.setdefault(name, tick)
            if (
                name in WORKERS
                and tick
                and kind in {"SUnitDoneEvent", "SUnitBornEvent"}
            ):
                trained += 1

    game = parse(path, on_tracker_event=observe)
    if game["build"] != 75689:
        raise ValueError("replacement prices require replay base build 75689")
    if stats is None or not STOP <= game["end"] == end:
        raise ValueError(
            "trace and replay must reach 5:00 with exact-loop resource stats"
        )
    completed = Counter(
        name for owner, name, done in live.values() if owner == side and done
    )
    unknown = completed.keys() - UNITS.keys() - NONCOMBAT
    unknown = sorted(name for name in unknown if not name.startswith("Beacon"))
    if unknown:
        raise ValueError(f"unclassified completed replay types {unknown}")
    field = {name: count for name, count in sorted(completed.items()) if name in FIELD}

    def first_of(types):
        matches = [(tick, name) for name, tick in first.items() if name in types]
        if matches:
            tick, name = min(matches)
            return {"unit": name, "loop": tick, "seconds": round(tick / FPS, 3)}
        return None

    def resources(suffix):
        return {
            resource.lower(): stats[f"m_scoreValue{resource}{suffix}"]
            for resource in ("Minerals", "Vespene")
        }

    return game, {
        "field": field,
        "field_value": sum(UNITS[name] * count for name, count in field.items()),
        "first_mobile_ground_defender": first_of(GROUND),
        "first_static_ground_defender": first_of(STATIC),
        "first_queen": first_of({"Queen", "QueenBurrowed"}),
        "workers_completed": trained,
        "workers_alive": sum(completed[name] for name in WORKERS),
        "bank": resources("Current"),
        "technology": resources("UsedCurrentTechnology"),
        "in_progress": {
            name.lower(): resources("UsedInProgress" + name)
            for name in ("Army", "Economy", "Technology")
        },
    }


def load_case(folder, comparison, source, binary):
    trace = json.loads((folder / f"{source}.json").read_bytes())
    replay = folder / f"{source}.SC2Replay"
    host = trace["host"]
    case, seed = comparison["case"], comparison["seed"]
    experiment = comparison["experiment"]
    if (
        trace["binary_sha256"] != binary
        or experiment
        not in {
            "difficulty-1 computer contested diagnostic",
            "difficulty-1 computer pre-contact diagnostic",
        }
        or trace["map_sha256"] != comparison["map_sha256"]
        or not re.fullmatch("[0-9a-f]{64}", trace["map_sha256"])
        or trace["replay_sha256"] != sha256(replay)
        or comparison["matching_start"] is not True
        or len({tuple(comparison["starts"][arm]) for arm in ARMS}) != 1
        or trace["start"] != comparison["starts"][source]
        or type(host["player_id"]) is not int
        or host["player_id"] not in (1, 2)
        or (source == "baseline" and host.get("play_book"))
    ):
        raise ValueError("trace binary, map, replay digest, start or baseline differs")
    verify(
        host,
        case,
        seed,
        host["loop_limit"],
        through_contact=comparison["experiment"]
        == "difficulty-1 computer contested diagnostic",
        through_limit=comparison.get("through_limit", False),
    )
    settings = lobby(replay, comparison["map"], host)
    game, value = replay_value(replay, host["player_id"], host["end_tick"])
    side = host["player_id"]
    ours, theirs = game["bases"][str(side)], game["bases"][str(3 - side)]
    if ours != [host["race"][0], *trace["start"]] or theirs[0] != host["opponent"][0]:
        raise ValueError("replay starting town halls differ from trace races or start")
    controls = {
        "case": case,
        "seed": seed,
        "map": comparison["map"],
        "map_sha256": trace["map_sha256"],
        "lobby": settings,
        "bases": game["bases"],
        "player_id": side,
        "speed": game["speed"],
        "loop_limit": host["loop_limit"],
        "experiment": experiment,
        "host": {key: host[key] for key in HOST_CONTROLS if key in host},
        "through_limit": comparison.get("through_limit", False),
    }
    return controls, {
        "binary_sha256": binary,
        "book": host.get("play_book"),
        "replay": str(replay),
        "replay_sha256": trace["replay_sha256"],
        "worker_idle": {
            str(minute): worker_idle(host, minute * LOOPS_PER_MINUTE)
            for minute in range(1, 6)
        },
        **value,
    }


def comparison_rows(arms, cases=(), expected_count=None):
    runs = defaultdict(dict)
    provenance = {}
    for label, directory, source, binary in arms:
        if source not in ARMS or not re.fullmatch("[0-9a-f]{64}", binary):
            raise ValueError(
                "each arm requires baseline or candidate and a full binary SHA-256"
            )
        if provenance.setdefault(label, (source, binary)) != (source, binary):
            raise ValueError(
                f"{label}: reuse the same source and binary for each directory"
            )
        directory = Path(directory)
        folders = {
            path.parent
            for name in (
                "comparison.json",
                *(f"{side}.{ext}" for side in ARMS for ext in ("json", "SC2Replay")),
            )
            for path in directory.glob(f"*/{name}")
        }
        if not folders:
            raise ValueError(f"{directory}: no prefix case folders")
        for folder in sorted(folders):
            try:
                comparison = json.loads((folder / "comparison.json").read_bytes())
                case = comparison["case"]["id"]
                if cases and case not in cases:
                    continue
                if not all(
                    (folder / f"{arm}.{ext}").is_file()
                    for arm in ARMS
                    for ext in ("json", "SC2Replay")
                ):
                    raise ValueError("missing a trace or replay in the pair")
                controls, value = load_case(folder, comparison, source, binary)
                key = case, controls["seed"], controls["map_sha256"]
                if key in runs[label]:
                    raise ValueError(f"duplicate case {key} in {label}")
                runs[label][key] = controls, value
            except (KeyError, OSError, TypeError, ValueError) as exc:
                raise ValueError(f"{folder} ({label}): {exc}") from exc

    if len(runs) < 2 or runs.keys() != {arm[0] for arm in arms}:
        raise ValueError("need at least two named arms with selected cases")
    reference = next(iter(runs.values()))
    if any(by_case.keys() != reference.keys() for by_case in runs.values()):
        raise ValueError("arm case, seed or map cohorts differ")
    if set(cases) - {key[0] for key in reference}:
        raise ValueError("requested cases missing from the cohort")
    if expected_count is not None and len(reference) != expected_count:
        raise ValueError(
            f"expected {expected_count} cases per arm, found {len(reference)}"
        )

    rows = []
    for key, (controls, _) in sorted(reference.items()):
        values = {}
        for label, by_case in runs.items():
            other, value = by_case[key]
            differences = [name for name in controls if controls[name] != other[name]]
            if differences:
                raise ValueError(f"{key} ({label}): mismatched controls {differences}")
            values[label] = value
        rows.append({"controls": controls, "arms": values})
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--arm",
        nargs=4,
        action="append",
        required=True,
        metavar=("LABEL", "RUN_DIR", "SOURCE", "BINARY_SHA256"),
        help="repeat to add comparison arms or extend one label to another map",
    )
    parser.add_argument(
        "--case",
        action="append",
        default=[],
        help="restrict to this case ID, repeat for multiple IDs",
    )
    parser.add_argument(
        "--expect-cases", type=int, help="require this many matched cases"
    )
    args = parser.parse_args()
    try:
        rows = comparison_rows(args.arm, args.case, args.expect_cases)
    except ValueError as exc:
        parser.error(str(exc))
    print(json.dumps({"loop": STOP, "cases": rows}, indent=2))


if __name__ == "__main__":
    main()
