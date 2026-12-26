"""Load verified quiet and professional replay rosters for macro comparisons."""

import json
import re
import sys
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import maxout_duel
from clips import _streams, hallucinated
from maxout import verify_replay_streams
from maxout_books import RACE_KEYS
from maxout_cohorts import RACE, RULES, opening_matches
from maxout_production import STOP, WINDOWS, WORKERS, tracker, window
from maxout_review import STEP, _checkpoints
from maxout_roster import category, rosters
from maxout_workers import worker_idle
from native_opening import sha256
from play_review import FPS, _replay_tools, clean, played_year

CASE_KEYS = ("id", "profile", "race", "opponent", "policy", "play_book")
PINS = ("map", "map_sha256", "binary_sha256", "replay_path", "replay_sha256")


def _read_rows(path):
    rows = json.loads(Path(path).read_bytes())
    if (
        not isinstance(rows, list)
        or not rows
        or any(not isinstance(row, dict) for row in rows)
    ):
        raise ValueError(f"expected a nonempty list of replay records in {path}")
    return rows


def _digest(path, expected):
    if not isinstance(expected, str) or not re.fullmatch(r"[a-f0-9]{64}", expected):
        raise ValueError(f"invalid replay fingerprint for {path}")
    if sha256(path) != expected:
        raise ValueError(f"replay hash mismatch for {path}")
    return expected


def _header(header):
    return header["m_version"]["m_baseBuild"], header["m_elapsedGameLoops"]


def _row(
    *,
    matchup,
    side,
    path,
    sha,
    build,
    end,
    frames,
    id=None,
    map=None,
    seed=None,
    book=None,
    year=None,
    cohort=None,
    first_loss=None,
    context,
):
    return {
        "id": id,
        "matchup": matchup,
        "map": map,
        "seed": seed,
        "book": book,
        "year": year,
        "cohort": cohort,
        "first_loss": first_loss,
        "side": side,
        "sha": sha,
        "path": str(path),
        "build": build,
        "end": end,
        "frames": frames,
        "context": context,
    }


def _quiet_report(record, folder):
    name = record["id"]
    if not isinstance(name, str) or not re.fullmatch(
        r"[A-Za-z0-9]+(?:-[A-Za-z0-9]+)+", name
    ):
        raise ValueError(f"invalid quiet case ID {name!r}")
    report = json.loads((folder / f"{name}.json").read_bytes())
    replay = folder / f"{name}.SC2Replay"
    case = {key: record[key] for key in CASE_KEYS if key in record}
    if report["case"] != case or any(record[k] != report[k] for k in PINS):
        raise ValueError(
            f"{name}: saved drill case or fingerprints differ from its matrix row"
        )
    if Path(record["replay_path"]).resolve() != replay:
        raise ValueError(f"{name}: replay pin differs from its saved sibling replay")
    for key in ("map_sha256", "binary_sha256"):
        if not isinstance(record[key], str) or not re.fullmatch(
            r"[a-f0-9]{64}", record[key]
        ):
            raise ValueError(f"{name}: invalid {key}")

    host, guest = report["host"], report["guest"]
    seed, limit = record["seed"], record["limit"]
    race, opponent = case["race"], case["opponent"]
    matchup = f"{RACE_KEYS.get(race)}v{RACE_KEYS.get(opponent)}"
    profile = case["profile"]
    pinned_random = profile in {"X", "XR"}
    if matchup in RULES:
        label = f"{profile}-{race[0]}" if pinned_random else profile
        if (
            not pinned_random and profile not in {race[0], f"{race[0]}R"}
        ) or name != f"{label}-v-{opponent[0]}":
            raise ValueError(f"{name}: mismatched fixed or pinned Random profile")
    if (
        matchup not in RULES
        or type(seed) is not int
        or not 0 < seed < 2**32
        or type(limit) is not int
        or not 0 < limit < 2**32
        or limit % 4
    ):
        raise ValueError(f"{name}: invalid pinned matchup, seed or loop limit")
    book = case.get("play_book")
    maxout_duel.verify(host, guest, seed, race, opponent, limit, play_book=book)
    flags = maxout_duel.POLICY_FLAGS
    policy = case["policy"]
    if (
        not isinstance(policy, dict)
        or policy.keys() - set(flags)
        or any(type(enabled) is not bool for enabled in policy.values())
        or not policy.get("gas")
        or not policy.get("expand")
        or any(bool(host.get(flag)) != policy.get(flag, False) for flag in flags)
        or profile.endswith("R") != policy.get("rush_goal", False)
        or host["race"] != race
        or host.get("opponent_requested") != opponent
        or (
            book is not None
            and any(
                policy.get(flag)
                for flag in ("rush_goal", "twelve_pool", "auto_opening")
            )
        )
    ):
        raise ValueError(f"{name}: host policy or race differs from its matrix row")
    checkpoints = _checkpoints(host)
    first_maxed = next(
        (f["tick"] for f in checkpoints if (f["used"], f["cap"]) == (200, 200)), None
    )
    if (
        host["result"] != record["result"]
        or host["end_tick"] != record["end_tick"]
        or checkpoints[-1] != record["final"]
        or record["first_used_200"] != first_maxed
        or (first_maxed != (host["end_tick"] if host["result"] == "Maxed" else None))
        or host["end_tick"] <= 0
    ):
        raise ValueError(f"{name}: inconsistent quiet outcome or first max-out loop")
    return host, guest, matchup, book, replay


def _quiet_replay(path, host, guest, map_name):
    with _streams(path) as (archive, header, protocol):
        build, end = _header(header)
        side = host.get("player_id")
        if type(side) is not int or side not in (1, 2):
            raise ValueError(f"{path}: invalid host player ID")
        # The matrix duplicates executable and map hashes, but only the replay
        # and its embedded map identity are available to this reader.
        description = protocol.decode_replay_initdata(
            archive.read_file("replay.initData")
        )["m_syncLobbyState"]["m_gameDescription"]
        details = protocol.decode_replay_details(archive.read_file("replay.details"))
        if (
            description["m_mapFileName"] != map_name.encode()
            or description["m_gameSpeed"] != 4
            or details["m_gameSpeed"] != 4
            or any(
                p["m_result"] != 0
                for p in details["m_playerList"]
                if p["m_observe"] == 0
            )
        ):
            raise ValueError(
                f"{path}: expected matching map, Faster game and no game-rule winner"
            )
        score = host.get("score") or {}
        for key in ("total_damage_dealt", "total_damage_taken"):
            damage = score.get(key)
            if (
                not isinstance(damage, dict)
                or set(damage) != {"energy", "life", "shields"}
                or any(
                    type(amount) not in (int, float) or amount != 0
                    for amount in damage.values()
                )
            ):
                raise ValueError(f"{path}: invalid quiet combat score")
        verify_replay_streams(archive, header, protocol, host, guest, side, 3 - side)
        events = list(
            protocol.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            )
        )
        frames = rosters(events, end)
        return build, end, side, frames[side], tracker(events)[side]


def _context(side, matchup, frames, loss):
    """Summarize output and construction using only evidence through five minutes."""
    race = next(name for name, code in RACE_KEYS.items() if code == matchup[0])
    halls = []
    for t, kind in side["builds"]:
        if t <= 0 or kind not in RACE:
            continue
        have = next(counts for tick, counts in reversed(frames) if tick <= t)
        halls.append(
            {
                "tick": t,
                "kind": kind,
                "completed": dict(have),
                "after_loss": loss is not None and loss <= t,
                "last_supply_sample": next(
                    (pair for pair in reversed(side["stats"]) if pair[0] <= t), None
                ),
            }
        )
    return {
        "prefix": opening_matches(matchup, side),
        "worker_births": [t for t, name in side["births"] if name == WORKERS[race]],
        "hall_starts": halls,
        "unlinked_workers": side["unlinked"],
        "windows": {
            name: window(side, race, *bounds) for name, bounds in WINDOWS.items()
        },
    }


def load_quiet(matrix_path):
    """Verify quiet standard cases and re-decode their actual host rosters.

    Full matrices also contain rush cases, which have no standard pro benchmark.
    Validate their host and idle guest receipts, then leave them ungraded.
    """
    matrix_path = Path(matrix_path).resolve()
    folder = matrix_path.parent
    pylibs = Path(__file__).resolve().parents[3] / "pylibs"
    if pylibs.is_dir() and str(pylibs) not in sys.path:
        sys.path.append(str(pylibs))
    quiet = []
    ids, hashes = set(), set()
    for record in _read_rows(matrix_path):
        host, guest, matchup, book, replay = _quiet_report(record, folder)
        digest = _digest(replay, record["replay_sha256"])
        name = record["id"]
        if name in ids or digest in hashes:
            raise ValueError(f"duplicate quiet case or replay for {name}")
        ids.add(name)
        hashes.add(digest)
        if any(
            record["policy"].get(flag)
            for flag in ("rush_goal", "twelve_pool", "auto_opening")
        ):
            continue
        build, end, side, frames, raw = _quiet_replay(
            replay, host, guest, record["map"]
        )
        context = _context(raw, matchup, frames, None)
        context["open_basic_slot_seconds"] = (
            round(
                STEP
                * sum(
                    c["idle_producers"] for c in host["checkpoints"] if c["tick"] < STOP
                )
                / FPS,
                2,
            )
            if host["race"] != "Zerg" and end >= STOP
            else None
        )
        context["worker_idle"] = {
            f"{minute}m": worker_idle(host, STOP * minute // 5)
            for minute in range(1, 6)
            if STOP * minute // 5 <= end and host["race"] != "Zerg"
        }
        quiet.append(
            _row(
                id=name,
                matchup=matchup,
                map=record["map"],
                seed=record["seed"],
                book=book,
                side=side,
                sha=digest,
                path=replay,
                build=build,
                end=end,
                frames=frames,
                context=context,
            )
        )
    return quiet


def _first_losses(events):
    """Return first loss caused by the opposing player through the input horizon."""
    live = {}
    losses = {}
    for event in events:
        if "m_unitTagIndex" not in event:
            continue
        index = event["m_unitTagIndex"]
        generation = event["m_unitTagRecycle"]
        kind = event["_event"].rsplit(".", 1)[-1]
        current = live.get(index)
        if kind in {"SUnitBornEvent", "SUnitInitEvent"}:
            illusion = hallucinated(event) or bool(
                current and current[0] == generation and current[4]
            )
            live[index] = (
                generation,
                event["m_controlPlayerId"],
                clean(event["m_unitTypeName"]),
                kind == "SUnitBornEvent",
                illusion,
            )
        elif current and current[0] == generation:
            _, owner, name, complete, illusion = current
            if kind == "SUnitDiedEvent":
                del live[index]
                if (
                    owner in (1, 2)
                    and complete
                    and not illusion
                    and event.get("m_killerPlayerId") == 3 - owner
                    and category(name)
                ):
                    losses.setdefault(owner, event["_gameloop"])
            elif kind == "SUnitOwnerChangeEvent":
                live[index] = (
                    generation,
                    event["m_controlPlayerId"],
                    name,
                    complete,
                    illusion,
                )
            elif kind == "SUnitTypeChangeEvent":
                live[index] = (
                    generation,
                    owner,
                    clean(event["m_unitTypeName"]),
                    complete,
                    illusion,
                )
            elif kind == "SUnitDoneEvent":
                live[index] = generation, owner, name, True, illusion
    return losses


def _pro_game(item):
    game, selected = item
    path = Path(game["path"])
    digest = _digest(path, game["sha"])
    tools = _replay_tools()
    archive = tools.StdlibMPQArchive(str(path))
    protocol = tools.StdlibS2Protocol
    header = protocol.decode_replay_header(
        archive.header["user_data_header"]["content"]
    )
    build, end = _header(header)
    details = archive.read_file("replay.details")
    raw, _ = tools.decode_versioned(details, 0)
    decoded = protocol.decode_replay_details(details)
    players = decoded["m_playerList"]
    year = played_year(raw.get(5))
    if (
        build != game["build"]
        or end < STOP
        or raw.get(12) != 4
        or sum(p["m_observe"] == 0 for p in players) != 2
    ):
        raise ValueError(f"{path}: invalid professional 1v1 replay or replay build")
    events = []
    for event in protocol.decode_replay_tracker_events(
        archive.read_file("replay.tracker.events")
    ):
        if event["_gameloop"] > STOP:
            break
        events.append(event)
    sides = tracker(events)
    races = {}
    for number, side in sides.items():
        starts = [name for tick, name in side["builds"] if not tick and name in RACE]
        if len(starts) != 1 or not side["stats"] or side["stats"][-1][0] != STOP:
            raise ValueError(
                f"{path}: missing starting race or live five-minute sample"
            )
        races[number] = RACE[starts[0]]
    frames = rosters(events, STOP)
    losses = _first_losses(events)
    results = []
    for row in selected:
        side = row["side"]
        matchup = f"{races[side]}v{races[3 - side]}"
        if (
            row["build"] != build
            or row["year"] != year
            or row["matchup"] != matchup
            or not opening_matches(matchup, sides[side])
        ):
            raise ValueError(
                f"{path}: selected professional side does not match its pinned cohort"
            )
        results.append(
            _row(
                matchup=matchup,
                map=clean(decoded["m_title"]),
                year=year,
                cohort=game["cohort"],
                side=side,
                sha=digest,
                path=path,
                build=build,
                end=end,
                frames=frames[side],
                first_loss=losses.get(side),
                context=_context(sides[side], matchup, frames[side], losses.get(side)),
            )
        )
    return results


def load_pro(reference_path, *, split="validation", since=2025, jobs=4):
    """Select and verify the recorded opening cohorts from a frozen reference."""
    if (
        split not in {"validation", "train"}
        or type(since) is not int
        or type(jobs) is not int
        or jobs < 1
    ):
        raise ValueError(
            "expected a split, an integer year and a positive worker count"
        )
    games = []
    seen = set()
    for game in _read_rows(reference_path):
        if game["split"] not in {"validation", "train"}:
            raise ValueError("unexpected frozen reference split")
        if game["sha"] in seen:
            raise ValueError("duplicate replay in frozen reference")
        seen.add(game["sha"])
        if game["split"] != split:
            continue
        matched = [row for row in game["sides"] if row["prefix"] is True]
        if any(type(row["year"]) is not int for row in matched):
            raise ValueError("missing or invalid date for a matching professional side")
        selected = [row for row in matched if row["year"] >= since]
        if not selected:
            continue
        if any(
            type(row["side"]) is not int
            or row["side"] not in (1, 2)
            or row["matchup"] not in RULES
            for row in selected
        ) or len({row["side"] for row in selected}) != len(selected):
            raise ValueError(
                "invalid or duplicate professional side in frozen reference"
            )
        games.append((game, selected))
    if jobs == 1:
        return [row for game in games for row in _pro_game(game)]
    with ProcessPoolExecutor(max_workers=jobs) as pool:
        return [row for game in pool.map(_pro_game, games, chunksize=5) for row in game]
