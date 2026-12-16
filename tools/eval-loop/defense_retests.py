"""Find first defenses worth repeating even when the game result did not change."""

import json
import re
import sqlite3
from contextlib import closing
from pathlib import Path

from loop import read
from replay_archive import digest as replay_digest
from situations import WINDOW


def verified_replays(docs, defense):
    """Pin the evidence to the actual two replays, even for unchanged wins."""
    keys = ("bot1", "bot2", "map", "random_seed")
    results = set()
    for arm, doc in docs.items():
        games = [
            g for g in doc["matches"] if [g.get(k) for k in keys] == defense["fixture"]
        ]
        if len(games) != 1:
            return False
        results.add(games[0].get("raw_result"))
        try:
            if replay_digest(Path(games[0]["replay_path"])) != defense[arm]["sha"]:
                return False
        except (OSError, KeyError, TypeError):
            return False
    return results in ({"Player1Win"}, {"Player2Win"})


def first_defense(db, sha):
    rows = db.execute(
        """SELECT matchup, tick, threat, context, outcome
           FROM cases JOIN sides USING (sha, side) JOIN games USING (sha)
           WHERE sha=? AND side=1 AND role='defend' AND complete=1
             AND source='loop' AND split='train' AND error='' AND threat!='Unknown'
           ORDER BY tick, seq""",
        (sha,),
    )
    for matchup, tick, threat, context, outcome in rows:
        ctx = json.loads(context)
        if ctx.get("scout") or ctx["site"] == "fallen base":
            continue
        return {
            "matchup": matchup,
            "threat": threat,
            "site": ctx["site"],
            "tick": tick,
            "workers": json.loads(outcome)["worker"][0],
            "sha": sha,
        }


def compare_first_defenses(db, row):
    if row["delta"] != 0 or row.get("differences") != []:
        return None
    if not re.fullmatch(r"[0-9]+-(external|screen)", row["run"]):
        return None
    fixture = row["fixture"]
    if (
        not isinstance(fixture, list)
        or len(fixture) != 4
        or not all(isinstance(x, (str, int)) for x in fixture)
    ):
        return None
    a, b = (first_defense(db, row[k]["sha"]) for k in ("candidate", "baseline"))
    if not a or not b or abs(a["tick"] - b["tick"]) > WINDOW:
        return None
    if any(a[k] != b[k] for k in ("matchup", "site", "threat")):
        return None
    # Use the same severe worker loss threshold as the situation report.
    if a["workers"] - b["workers"] < 5:
        return None
    return {"run": row["run"], "fixture": fixture, "candidate": a, "baseline": b}


def defense_drops(runtime):
    """Use training replays only. Missing or busy archives should never stop play."""
    archive = runtime / "play/sources-review/decisions.sqlite"
    openings = runtime / "opening-pairs.json"
    if not archive.is_file() or not openings.is_file():
        return []
    drops = []
    try:
        with closing(
            sqlite3.connect(
                archive.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.1
            )
        ) as db:
            for row in read(openings):
                try:
                    drop = compare_first_defenses(db, row)
                    if drop:
                        drops.append(drop)
                except (KeyError, TypeError, ValueError, IndexError, AttributeError):
                    continue
    except (OSError, sqlite3.Error, ValueError, TypeError):
        return []
    return sorted(
        drops,
        key=lambda d: (
            d["candidate"]["tick"],
            d["baseline"]["workers"] - d["candidate"]["workers"],
            d["run"],
        ),
    )
