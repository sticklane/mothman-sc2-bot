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


def publish(root):
    from scorecard import standings

    root = root.resolve()
    data = collect(root.parent.parent)
    if not data["games"]:
        return
    report = standings(root)
    if report:
        data["ladder"] = {
            "at": report["at"],
            "ratings": {b["name"]: b["elo"] for b in report["bots"]},
        }
    for g in data["games"]:
        if not (root / "play" / (g["sha"] + ".review.js")).is_file():
            g["sha"] = ""
    html = Path(__file__).with_name("performance.html").read_text()
    save(root / "performance.html", html.replace("GAME_DATA_PLACEHOLDER", encode(data)))
    save(root / "performance.json", encode(data))
