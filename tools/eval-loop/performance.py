"""Match-level evidence for conditional performance ratings, kept off the ladder."""

import hashlib
import json
import re
from collections import Counter, defaultdict
from functools import lru_cache
from pathlib import Path

import archetypes
from play_review import encode, save

BOT = re.compile(r"Mothman-[PTZX][2C]?")
MATCHUP = re.compile(r"[PTZ]v[PTZ]")


@lru_cache(maxsize=2)
def inventory(path, stamp):
    if not stamp:
        return {}
    return {
        m["sha256"]: m["sides"]
        for m in json.loads(path.read_text())["observations"]
        if m["source"] == "prod_aiarena"
    }


@lru_cache(maxsize=4096)
def identity(path, stamp, size):
    return hashlib.sha256(path.read_bytes()).hexdigest()


@lru_cache(maxsize=4096)
def classify(path, sha):
    _, _, match = archetypes._parse(
        (archetypes.REPO, path, sha, "arena", "prod_aiarena", None)
    )
    return match["sides"] if match else []


def rejection(meta):
    bot = meta["our_bot_name"]
    opponent = meta["opp_bot_name"]
    if (
        not BOT.fullmatch(bot)
        or meta.get("both_ours")
        or opponent.lower().startswith("mothman-")
    ):
        return "Self-play or unknown entry"
    result = meta.get("result")
    if meta.get("result_cause", "").lower() != "game_rules" or result not in {
        "win",
        "loss",
        "tie",
    }:
        return "No game result or technical failure"
    elo = meta.get("opp_elo_before")
    if type(elo) is not int or elo <= 0:
        return "Missing pregame rating"
    if (
        "opp_resultant_elo" in meta
        and elo + meta.get("opp_elo_change", 0) != meta["opp_resultant_elo"]
    ):
        return "Conflicting ratings"
    return None


def evidence(meta, sides, key):
    bot = meta["our_bot_name"]
    opponent = meta["opp_bot_name"]
    result = meta["result"]
    by_name = {row["participant"]: row for row in sides}
    if len(sides) != 2 or bot not in by_name or opponent not in by_name:
        return "Missing or conflicting replay labels"
    us, them = by_name[bot], by_name[opponent]
    mu = us["matchup"]
    if (
        us["player_id"] != meta["our_participant_number"]
        or not MATCHUP.fullmatch(mu)
        or mu[::-1] != them["matchup"]
        or (bot[8] != "X" and mu[0] != bot[8])
        or (result != "tie" and bool(us["win"]) != (result == "win"))
    ):
        return "Conflicting replay perspective"
    return {
        "id": meta["match_id"],
        "at": meta["created"],
        "bot": bot,
        "opp": opponent,
        "elo": meta["opp_elo_before"],
        "result": result,
        "mu": mu,
        "ours": us["archetype"],
        "theirs": them["archetype"],
        "side": us["player_id"],
        "sha": key,
    }


def collect(arena):
    index = arena / "eval-loop/archetypes.json"
    lookup = inventory(index, index.stat().st_mtime_ns if index.exists() else 0)
    grouped = defaultdict(list)
    rejects = Counter()
    for path in sorted(
        (arena / "prod_aiarena").glob("run_*/aiarena-replays/*_meta.json")
    ):
        try:
            meta = json.loads(path.read_text())
            if int(meta["match_id"]) != int(path.name.split("_")[0]):
                raise ValueError("Match ID mismatch")
            grouped[meta["match_id"]].append((meta, path.parent))
        except (ValueError, KeyError, TypeError, OSError):
            rejects["Unreadable metadata"] += 1
    games = []
    seen = set()
    for mid, versions in grouped.items():
        try:
            # The same game can occur in several downloads. Use the richest
            # record, and never silently pick a winner among conflicting results.
            meta = max(versions, key=lambda r: bool(r[0].get("opp_elo_before")))[0]
            if (
                len(
                    {
                        (v.get("result"), v.get("our_bot_name"), v.get("opp_bot_name"))
                        for v, _ in versions
                        if v.get("result") in ("win", "loss", "tie")
                    }
                )
                > 1
            ):
                rejects["Conflicting match copies"] += 1
                continue
            reason = rejection(meta)
            if reason:
                rejects[reason] += 1
                continue
            files = {
                p for _, folder in versions for p in folder.glob(f"{mid}_*.SC2Replay")
            }
            sources = {
                identity(p, p.stat().st_mtime_ns, p.stat().st_size): p for p in files
            }
            if len(sources) != 1:
                rejects["Missing or conflicting replay"] += 1
                continue
            sha, source = next(iter(sources.items()))
            if sha in seen:
                rejects["Repeated replay"] += 1
                continue
            row = evidence(meta, lookup.get(sha) or classify(source, sha), sha)
            if isinstance(row, str):
                rejects[row] += 1
                continue
            seen.add(sha)
            games.append(row)
        except (KeyError, ValueError, OSError, TypeError, AttributeError):
            rejects["Incomplete record"] += 1
    return {
        "games": sorted(games, key=lambda g: (g["at"], g["id"])),
        "excluded": dict(rejects),
    }


@lru_cache(maxsize=2)
def event_headers(path, stamp, size):
    # The smaller situations index omits the result cause. Discard the bulky
    # tracker events after reading the replay-derived races and listing data.
    rows = json.loads(path.read_bytes())
    if not isinstance(rows, list):
        raise TypeError("Invalid replay listing")
    fields = (
        "id",
        "name",
        "enemy",
        "matchup",
        "race",
        "version",
        "time",
        "outcome",
        "reason",
        "delta",
    )
    return [
        {k: row.get(k) for k in fields} if isinstance(row, dict) else {} for row in rows
    ]


CONFIRMED_TIMEOUT = "Replay-confirmed timeout"
OPPONENT_CRASH = "Listed opponent crash with replay-confirmed winner"


def _replay_players(path):
    from clips import _streams

    with _streams(path) as (archive, header, protocol):
        if header["m_elapsedGameLoops"] <= 0:
            return []
        details = protocol.decode_replay_details(archive.read_file("replay.details"))
        return [
            (p["m_name"].decode(), p["m_race"].decode()[0], p["m_result"])
            for p in details["m_playerList"]
        ]


def _confirmed_interruption(folder, row):
    """Require a played replay with both players and the listed winner."""
    path = folder / f"{row['id']}.SC2Replay"
    try:
        before = path.stat()
        players = _replay_players(path)
        after = path.stat()
    except Exception as exc:
        # Corrupt MPQ and protocol parsers raise different decoder errors.
        raise ValueError(f"Cannot verify interrupted game in {path.name}") from exc
    if (before.st_ino, before.st_size, before.st_mtime_ns) != (
        after.st_ino,
        after.st_size,
        after.st_mtime_ns,
    ):
        return False
    ours = (row["name"], row["race"])
    theirs = (row["enemy"], row["matchup"][2])
    winner, loser = (ours, theirs) if row["outcome"] == "WIN" else (theirs, ours)
    expected = [(*winner, 1), (*loser, 2)]
    if row["reason"] in ("PLAYER1TIMEOUT", "PLAYER1CRASH"):
        expected.reverse()
    return players == expected


def recent(snapshot):
    """Return only recorded outcomes. The listing lacks opponent pregame Elo."""
    from scorecard import REPLAY_ENTRIES, utc_time

    at, coverage, bots, doc = snapshot
    since = utc_time(doc.get("since"))
    path = coverage.with_name("all-events.json")
    if not since or since > at:
        return None
    try:
        expected = {tuple(pair) for pair in doc["expected"]}
        unverified = {(g["id"], g["name"]) for g in doc.get("listing_regressions", [])}
        stat = path.stat()
        events = event_headers(path, stat.st_mtime_ns, stat.st_size)
    except (KeyError, TypeError, OSError, ValueError):
        return None
    uploaded = {b["name"]: utc_time(b["updated"]) for b in bots}
    rejected = Counter()
    games = {}
    conflicts = set()
    for r in events:
        mid = r.get("id")
        bot = r.get("name")
        if (
            type(mid) is not int
            or mid < 1
            or not isinstance(bot, str)
            or bot not in REPLAY_ENTRIES
            or bot not in uploaded
        ):
            rejected["Invalid entry"] += 1
            continue
        opp, mu = r["enemy"], r["matchup"]
        if not isinstance(opp, str) or not opp.strip():
            rejected["Invalid opponent"] += 1
            continue
        if opp.strip().lower().startswith("mothman-"):
            rejected["Self-play perspectives"] += 1
            continue
        started = utc_time(r["time"])
        if (
            (mid, bot) not in expected
            or (mid, bot) in unverified
            or r["version"] != REPLAY_ENTRIES[bot]
            or not started
            or not since <= started <= at
            or not isinstance(mu, str)
            or not MATCHUP.fullmatch(mu)
            or mu[0] != r["race"]
            or (bot[8] != "X" and mu[0] != bot[8])
            or type(r["delta"]) is not int
            or r["outcome"] not in ("WIN", "TIE", "LOSS")
        ):
            rejected["Invalid or unverified result"] += 1
            continue
        # The listing supplies the cause. The replay must independently
        # confirm both slots, races and the outcome. Our own crashes and
        # ambiguous crash reports still block promotion.
        timeout = r["reason"] in ("PLAYER1TIMEOUT", "PLAYER2TIMEOUT")
        opponent_crash = r["outcome"] == "WIN" and r["reason"] in (
            "PLAYER1CRASH",
            "PLAYER2CRASH",
        )
        if timeout or opponent_crash:
            cause = CONFIRMED_TIMEOUT if timeout else OPPONENT_CRASH
            try:
                confirmed = r["outcome"] != "TIE" and _confirmed_interruption(
                    path.parent, r
                )
            except ValueError:
                confirmed = False
            rejected[cause if confirmed else "Invalid or unverified result"] += 1
            continue
        if (
            r["reason"] != "TIE"
            if r["outcome"] == "TIE"
            else r["reason"] not in ("PLAYER1WIN", "PLAYER2WIN")
        ):
            rejected["Invalid or unverified result"] += 1
            continue
        game = {
            "id": mid,
            "bot": bot,
            "opp": opp,
            "at": started.isoformat(),
            "mu": mu,
            "result": r["outcome"].lower(),
            "delta": r["delta"],
            "after_upload": started >= uploaded[bot],
        }
        if mid in games and games[mid] != game:
            conflicts.add(mid)
        games[mid] = game
    for mid in conflicts:
        del games[mid]
        rejected["Conflicting match copies"] += 1
    return {
        "since": since.isoformat(),
        "at": at.isoformat(),
        "uploads": {name: dt.isoformat() for name, dt in uploaded.items()},
        "games": sorted(games.values(), key=lambda g: (g["at"], g["id"])),
        "excluded": dict(rejected),
    }


def link_reviews(root, index, games):
    """Join by match and player. Either participant can own a review."""
    from games import document

    rows = document((root / index).with_suffix(".json")).get("games")
    if not isinstance(rows, list):
        return
    by_id = {g["id"]: g for g in games}
    for row in rows:
        if not isinstance(row, dict) or type(row.get("id")) is not int:
            continue
        game = by_id.get(row["id"])
        if not game or game["bot"] != row.get("name"):
            continue
        key = row.get("key")
        if key not in (f"{game['id']}-1", f"{game['id']}-2"):
            continue
        link = Path(index).with_name(key + ".html")
        if (root / link).is_file():
            game["review"] = str(link)


def publish(root):
    from scorecard import production_index, replay_snapshot, standings

    root = root.resolve()
    data = collect(root.parent.parent)
    snapshot = replay_snapshot(root.parent.parent)
    if snapshot:
        data["recent"] = recent(snapshot)
        index = production_index(root, snapshot[1].parent.name)
        if index:
            data["review"] = index
            if data["recent"]:
                from resource_evidence import ladder_income

                games = data["recent"]["games"]
                link_reviews(root, index, games)
                ladder_income(snapshot[1].parent, games)
    report = standings(root, snapshot)
    if not data["games"] and not report and not data.get("recent"):
        return
    if report:
        data["ladder"] = {
            "at": report["at"],
            "ratings": {b["name"]: b["elo"] for b in report["bots"]},
        }
        if "source" in report:
            data["ladder"]["uploads"] = {
                b["name"]: b["updated"] for b in report["bots"]
            }
    for g in data["games"]:
        if not (root / "play" / (g["sha"] + ".review.js")).is_file():
            g["sha"] = ""
    html = Path(__file__).with_name("performance.html").read_text()
    save(root / "performance.html", html.replace("GAME_DATA_PLACEHOLDER", encode(data)))
    save(root / "performance.json", encode(data))
