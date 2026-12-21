#!/usr/bin/env python3
"""Refresh AI Arena tracker data, one row per (match ID, Mothman player).

Run with python3 -B. Uses requests and the arena's mpyq and s2protocol
installations in ~/sc2-local-arena/pylibs. All generated files stay in the
arena. The start date selects a time window, not a guarantee of build identity.
"""

import argparse
import base64
import fcntl
import hashlib
import importlib.util
import inspect
import json
import math
import sys
import tempfile
from collections import Counter
from datetime import UTC, datetime
from functools import cache
from pathlib import Path
from string import Template
from urllib.parse import urlparse

import requests

EVAL = Path(__file__).resolve().parent / "eval-loop"
sys.path.insert(0, str(EVAL))
from clips import hallucinated

ARENA = Path.home() / "sc2-local-arena"
DEFAULT_ROOT = ARENA / "replay-review-867078a6"
DEFAULT_SINCE = "2026-12-16T14:42:00Z"
VERSIONS = {
    f"Mothman-{race}{suffix}": group
    for race in "ZTPX"
    for suffix, group in [("", "v1"), ("2", "v2"), ("C", "vc")]
}
HALLS = {
    "CommandCenter",
    "Hatchery",
    "Nexus",
    "OrbitalCommand",
    "PlanetaryFortress",
    "Lair",
    "Hive",
}
PAGE = 50
LISTING_FIELDS = ("id", "name", "version", "time", "reason", "outcome", "delta")
RATED = ("WIN", "LOSS", "TIE")


def relay(kind, number):
    return base64.b64encode(f"{kind}Type:{number}".encode()).decode()


def progress(row):
    return row["outcome"] in RATED, bool(row["reason"]), bool(row["time"])


def listing(session, since):
    """Rescan metadata to catch late results. Match IDs are not start-ordered."""
    bots, entries = {}, {}
    offset = 0
    required = set(VERSIONS)
    while required:
        query = Template("""
        { bots(userId:"$user", first:50) { edges { node {
            name botZipUpdated
            competitionParticipations(first:10) { edges { node { elo active competition { databaseId } } } }
            matchParticipations(first:$limit, offset:$offset, competitionId:"$competition", matchStartedAfter:$since) {
                pageInfo { hasNextPage }
                edges { node { result resultCause eloChange
                    match { databaseId started result { type replayFile } }
                } }
            }
        } } } }
        """).substitute(
            user=relay("User", 3871),
            limit=PAGE,
            offset=offset,
            competition=relay("Competition", 38),
            since=json.dumps(since),
        )
        response = session.get(
            "https://aiarena.net/graphql/", params={"query": query}, timeout=60
        )
        response.raise_for_status()
        payload = response.json()
        if payload.get("errors"):
            raise RuntimeError("AI Arena returned incomplete GraphQL data")
        more, seen = set(), set()
        for edge in payload["data"]["bots"]["edges"]:
            bot = edge["node"]
            name = bot["name"]
            if name not in required:
                continue
            seen.add(name)
            cp = next(
                e["node"]
                for e in bot["competitionParticipations"]["edges"]
                if e["node"]["competition"]["databaseId"] == 38
            )
            bots[name] = {
                "version": VERSIONS[name],
                "elo": cp["elo"],
                "active": cp["active"],
                "uploaded_at": bot["botZipUpdated"],
            }
            page = bot["matchParticipations"]
            if offset and not page["edges"]:
                raise RuntimeError(f"AI Arena omitted a promised page for {name}")
            before = len(entries)
            for item in page["edges"]:
                p = item["node"]
                match = p["match"]
                result = match["result"] or {}
                mid = int(match["databaseId"])
                row = {
                    "id": mid,
                    "name": name,
                    "version": VERSIONS[name],
                    "time": match["started"],
                    "reason": result.get("type") or p["resultCause"],
                    "outcome": p["result"],
                    "delta": p["eloChange"] or 0,
                }
                # Offset pages can overlap as the queue changes. Retain both
                # the most complete result and any available download link.
                prior, url = entries.get((mid, name), (None, None))
                if prior and progress(prior) > progress(row):
                    row = prior
                entries[mid, name] = row, result.get("replayFile") or url
            if page["pageInfo"]["hasNextPage"]:
                if len(entries) == before:
                    raise RuntimeError(f"AI Arena pagination stalled for {name}")
                more.add(name)
        if required - seen:
            raise RuntimeError("AI Arena listing is missing expected Mothman bots")
        required = more
        offset += PAGE
    return bots, entries


@cache
def protocol(build):
    # Load the installed build directly. s2protocol.versions uses the removed imp module.
    path = ARENA / "pylibs/s2protocol/versions" / f"protocol{int(build)}.py"
    spec = importlib.util.spec_from_file_location(path.stem, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def decode(path, name):
    import mpyq

    archive = mpyq.MPQArchive(str(path))
    header = protocol(95299).decode_replay_header(
        archive.header["user_data_header"]["content"]
    )
    reader = protocol(header["m_version"]["m_baseBuild"])
    players = reader.decode_replay_details(archive.read_file("replay.details"))[
        "m_playerList"
    ]
    if len(players) != 2:
        raise ValueError("Expected two players")
    index = [p["m_name"].decode() for p in players].index(name)
    race, other = (players[i]["m_race"].decode()[0] for i in (index, 1 - index))
    events = reader.decode_replay_tracker_events(
        archive.read_file("replay.tracker.events")
    )
    return dict(
        enemy=players[1 - index]["m_name"].decode(),
        race=race,
        matchup=race + "v" + other,
        **tracker(events, index + 1),
    )


def tracker(events, us):
    """Preserve subsecond timing and killer identities, even after a detonation."""
    them = 3 - us
    stats, halls = {1: [], 2: []}, {1: {}, 2: {}}
    units, births, deaths = {}, [], []
    illusions = set()
    sec = 0
    for e in events:
        kind = e["_event"].split(".")[-1]
        # 112 loops per five seconds. Exact boundaries must remain integral.
        sec = e["_gameloop"] * 5 / 112
        if kind == "SPlayerStatsEvent":

            def value(key, scores=e["m_stats"]):
                return scores["m_scoreValue" + key]

            def resources(field):
                return value("Minerals" + field) + value("Vespene" + field)

            def committed(category):
                return sum(
                    resources(prefix + category)
                    for prefix in ("UsedCurrent", "UsedInProgress", "Lost")
                )

            stats[e["m_playerId"]].append(
                [
                    sec,
                    value("WorkersActiveCount"),
                    resources("UsedActiveForces"),
                    value("MineralsCurrent"),
                    value("VespeneCurrent"),
                    round(value("FoodUsed") / 4096, 1),
                    int(value("FoodMade") / 4096),
                    resources("KilledArmy"),
                    {
                        "current": resources("UsedCurrentArmy"),
                        "lost": resources("LostArmy"),
                        "training": resources("UsedInProgressArmy"),
                        "rate": resources("CollectionRate"),
                        "economy": committed("Economy"),
                        "technology": committed("Technology"),
                    },
                ]
            )
        if "m_unitTagIndex" not in e:
            continue
        tag = e["m_unitTagIndex"], e["m_unitTagRecycle"]
        if kind == "SUnitBornEvent" and hallucinated(e):
            illusions.add(tag)
        if tag in illusions:
            continue
        if kind in ("SUnitBornEvent", "SUnitInitEvent", "SUnitTypeChangeEvent"):
            player = e.get("m_controlPlayerId", units.get(tag, (None,))[0])
            unit = e["m_unitTypeName"].decode()
            units[tag] = player, unit
            if player in halls:
                if unit in HALLS and "m_x" in e:
                    halls[player][tag] = e["m_x"], e["m_y"]
                if e["_gameloop"] > 0:
                    births.append(
                        [sec, player == us, unit, tag[0], e.get("m_x"), e.get("m_y")]
                    )
        elif kind == "SUnitOwnerChangeEvent" and tag in units:
            # Disguises and temporary control can change the player credited
            # at death without creating another unit.
            previous, unit = units[tag]
            owner = e["m_controlPlayerId"]
            units[tag] = owner, unit
            position = halls.get(previous, {}).pop(tag, None)
            if position and owner in halls:
                halls[owner][tag] = position
        elif kind == "SUnitDiedEvent" and tag in units:
            player, unit = units[tag]
            if player not in halls:
                continue
            halls[player].pop(tag, None)
            if e.get("m_killerPlayerId") != 3 - player:
                continue
            killer = units.get(
                (e.get("m_killerUnitTagIndex"), e.get("m_killerUnitTagRecycle")),
                (0, "?"),
            )[1]
            xy = e["m_x"], e["m_y"]
            distances = [
                round(
                    min(
                        (math.dist(xy, base) for base in halls[p].values()), default=999
                    )
                )
                for p in (us, them)
            ]
            deaths.append([sec, player == us, unit, killer, *xy, *distances, tag[0]])
    if not stats[us] or not stats[them]:
        raise ValueError("Missing tracker stats")
    return {
        "sec": math.ceil(sec),
        "deaths": deaths,
        "births": births,
        "us": stats[us],
        "them": stats[them],
    }


# Include all tracker inputs here so changes to polling and file retrieval
# alone can reuse decoded evidence.
DECODER = hashlib.sha256(
    b"".join(inspect.getsource(fn).encode() for fn in (protocol, decode, tracker))
    + json.dumps(sorted(HALLS)).encode()
    + (EVAL / "clips.py").read_bytes()
).digest()


def write_json(path, value):
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as tmp:
        json.dump(value, tmp, separators=(",", ":"))
    Path(tmp.name).replace(path)


def replay(session, root, sources, row, url):
    filename = f"{row['id']}.SC2Replay"

    def replace(content):
        with tempfile.NamedTemporaryFile(dir=root, delete=False) as tmp:
            tmp.write(content)
        path = Path(tmp.name)
        try:
            data = decode(path, row["name"])
            path.replace(root / filename)
            return data, root / filename
        finally:
            path.unlink(missing_ok=True)

    failure = None
    for folder in sources:
        path = folder / filename
        if path.is_file():
            try:
                if failure is None:
                    return decode(path, row["name"]), path
                # Both the tracker and situation review select the root first.
                return replace(path.read_bytes())
            except Exception as exc:  # noqa: BLE001 - a corrupt archive can fail at any decoding stage
                failure = exc
    if failure and not url:
        raise failure
    parsed = urlparse(url)
    if (
        parsed.scheme != "https"
        or not parsed.hostname
        or not parsed.hostname.endswith((".amazonaws.com", ".aiarena.net"))
    ):
        raise ValueError("Unexpected replay host")
    response = session.get(url, timeout=45)
    response.raise_for_status()
    if not response.content.startswith(b"MPQ"):
        raise ValueError("Invalid replay")
    return replace(response.content)


def refresh(session, root, since):
    bots, entries = listing(session, since)
    sources = [root, *sorted(root.parent.glob(root.name + "-*"))]
    target = root / "all-events.json"
    coverage = root / "coverage.json"
    previous = json.loads(coverage.read_text()) if coverage.exists() else {}
    if not previous.get("since") or datetime.fromisoformat(
        previous["since"]
    ) != datetime.fromisoformat(since):
        previous = {}
    known = {tuple(key) for key in previous.get("expected", [])}
    waiting_rows = {(r["id"], r["name"]): r for r in previous.get("pending", [])}
    rows = {}
    files = {}
    for folder in sources:
        for path in folder.glob("[0-9]*.SC2Replay"):
            files.setdefault(path.stem, path)
    # Only a matching replay and decoder can supply cached tracker evidence.
    if target.exists():
        for row in json.loads(target.read_text()):
            key = row["id"], row["name"]
            if key in entries or key in known:
                rows[key] = row

    def stamp(path):
        return hashlib.sha256(DECODER + path.read_bytes()).hexdigest()

    pending, expected, regressions = {}, set(), []
    added = 0

    def include(row, url):
        nonlocal added
        key = row["id"], row["name"]
        expected.add(key)
        mid = str(row["id"])
        path = files.get(mid)
        if not url and not path:
            rows.pop(key, None)
            pending[key] = dict(row, status="unavailable")
            return
        try:
            if path and key in rows and rows[key].get("stamp") == stamp(path):
                rows[key].update(row, version=VERSIONS[row["name"]])
                return
            data, files[mid] = replay(session, root, sources, row, url)
            rows[key] = dict(row, **data, stamp=stamp(files[mid]))
            added += 1
        except Exception as exc:  # noqa: BLE001 - isolate decoder failures and omit signed URLs
            rows.pop(key, None)
            pending[key] = dict(row, status="error", error=type(exc).__name__)

    # Match-level links may arrive on just one of two participations.
    links = {mid: url for (mid, _), (_, url) in entries.items() if url}
    for key in sorted(entries.keys() | known):
        mid, name = key
        row, url = entries.get(key, (None, None))
        url = url or links.get(mid)
        available = url or str(mid) in files
        finished = row and (row["outcome"] in RATED or (row["reason"] and available))
        if not finished and key in known:
            # Offset pagination can lose a result. Keep the last finished
            # metadata in this window, including games still waiting for a file.
            status = "missing" if row is None else "unfinished"
            regressions.append({"id": mid, "name": name, "status": status})
            prior = rows.get(key) or waiting_rows.get(key)
            if not prior or not all(field in prior for field in LISTING_FIELDS):
                expected.add(key)
                rows.pop(key, None)
                pending[key] = {
                    "id": mid,
                    "name": name,
                    "status": "error",
                    "error": "Missing metadata",
                }
                continue
            row = {field: prior[field] for field in LISTING_FIELDS}
        elif not finished:
            rows.pop(key, None)
            status = "in_progress" if row["time"] else "queued"
            pending[key] = dict(row, status="unrated" if row["reason"] else status)
            continue
        include(row, url)

    # A replay identifies both participants even if one participation has
    # never appeared in the feed. Review both sides and keep the gap open
    # until the missing player's actual result arrives.
    for row in list(rows.values()):
        mid, enemy = row["id"], row.get("enemy")
        key = mid, enemy
        if enemy not in bots or key in expected:
            continue
        status = "unfinished" if key in entries else "missing"
        regressions.append({"id": mid, "name": enemy, "status": status})
        pending.pop(key, None)
        include(
            {
                "id": mid,
                "name": enemy,
                "version": VERSIONS[enemy],
                "time": row["time"],
                "reason": None,
                "outcome": "PENDING",
                "delta": 0,
            },
            None,
        )
    events = sorted(rows.values(), key=lambda r: (r["time"] or "", r["id"], r["name"]))
    versions = {}
    for version in sorted(set(VERSIONS.values())):
        group = [r for r in events if r["version"] == version]
        outcomes = Counter(r["outcome"] for r in group)
        versions[version] = {
            "win": outcomes["WIN"],
            "loss": outcomes["LOSS"],
            "tie": outcomes["TIE"],
            "unrated": len(group)
            - outcomes["WIN"]
            - outcomes["LOSS"]
            - outcomes["TIE"],
            "delta": sum(r["delta"] for r in group),
            "perspectives": len(group),
        }
    report = {
        "since": since,
        "updated_at": datetime.now(UTC).isoformat(),
        "bots": bots,
        "versions": versions,
        "matches": len({r["id"] for r in events}),
        "perspectives": len(events),
        "expected": sorted(expected),
        "listing_regressions": regressions,
        "pending": list(pending.values()),
    }
    write_json(target, events)
    write_json(coverage, report)
    waiting = Counter(r["status"] for r in pending.values())
    print(
        f"{report['matches']} matches, {len(events)} perspectives, {added} decoded, "
        f"{waiting['queued']} queued, {waiting['in_progress']} playing, "
        f"{waiting['unrated']} unrated without replay, "
        f"{waiting['unavailable'] + waiting['error']} missing or failed, "
        f"{len(regressions)} listing regressions"
    )
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
    parser.add_argument("--since", default=DEFAULT_SINCE)
    args = parser.parse_args()
    root = args.root.expanduser().resolve()
    if (
        not root.is_relative_to(ARENA.resolve())
        or datetime.fromisoformat(args.since).tzinfo is None
    ):
        parser.error(
            "Use a directory under ~/sc2-local-arena and a timezone-aware date"
        )
    root.mkdir(parents=True, exist_ok=True)
    sys.path.insert(0, str(ARENA / "pylibs"))
    with (root / ".refresh.lock").open("a") as lock, requests.Session() as session:
        fcntl.flock(lock, fcntl.LOCK_EX)
        refresh(session, root, args.since)
        if root == DEFAULT_ROOT:
            # The optional training report must never block production review.
            try:
                import matchup_priorities

                matchup_priorities.refresh(root, session, write_json)
            except Exception as error:  # noqa: BLE001 - preserve replay review on ratings errors
                print(
                    f"Matchup priorities unavailable: {type(error).__name__}",
                    file=sys.stderr,
                )
