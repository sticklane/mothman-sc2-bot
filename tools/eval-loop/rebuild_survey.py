"""Review repeated construction losses in the completed games in an Arena roster."""

import argparse
import json
import re
import sqlite3
from collections import Counter, defaultdict
from pathlib import Path

from rebuild_drill import recovery
from replay_archive import OUTPUT, VERSION, load


def summarize(bots, games):
    rows = []
    missing = []
    seen = set()
    for bot in bots:
        name = bot["name"]
        for result in bot["recent_participations"]:
            if result["resultant_elo"] is None:
                continue
            match, side = result["match"], result["participant_number"]
            if (match, side) in seen:
                continue
            seen.add((match, side))
            records = [
                g for g in games(match) if g["names"][side - 1].lower() == name.lower()
            ]
            if len(records) != 1:
                missing.append([match, side, name])
                continue
            stats = recovery(records[0], side, 0)
            repeated = Counter(
                a["name"] for a in stats["attempts"] if a["repeat_enemy_kill"]
            )
            rows.append(
                {
                    "match": match,
                    "bot": name,
                    "side": side,
                    "result": result["result"],
                    "repeated_failures": stats["repeated_failures"],
                    "enemy_confirmed": repeated,
                }
            )
    return {
        "games": len({r["match"] for r in rows}),
        "rows": rows,
        "missing_or_ambiguous": missing,
    }


def survey(roster, archive):
    keys = defaultdict(set)
    with sqlite3.connect(
        (archive / "archive.sqlite").resolve().as_uri() + "?mode=ro", uri=True
    ) as db:
        for path, key in db.execute(
            "select path,sha from files join games using(sha) where status='ready' and version=?",
            (VERSION,),
        ):
            match = re.match(r"(\d+)(?:_|\.SC2Replay$)", Path(path).name)
            if match:
                keys[int(match[1])].add(key)
    return summarize(
        roster["bots"], lambda n: (load(archive, k) for k in sorted(keys[n]))
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("roster", type=Path)
    parser.add_argument("--archive", type=Path, default=OUTPUT)
    args = parser.parse_args()
    print(json.dumps(survey(json.loads(args.roster.read_bytes()), args.archive)))
