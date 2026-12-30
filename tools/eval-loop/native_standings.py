"""Verify AI Arena standings against the 16 frozen ladder archives."""

import argparse
import json
import re
from pathlib import Path

from native_round_robin import digest, write_json
from scorecard import COHORTS, ENGINES, utc_time

COMPETITION = 38
BOT_IDS = {
    f"Mothman-{slot}{suffix}": first + offset
    for suffix, first in (("", 1458), ("2", 1505), ("C", 1518), ("R", 1602))
    for offset, slot in enumerate("ZTPX")
}
RACES = {"Z": (2, "Z"), "T": (1, "T"), "P": (3, "P"), "X": (4, "R")}
COUNTS = ("match_count", "win_count", "loss_count", "tie_count", "crash_count")


def verified_snapshot(summary, expected, run_id, at):
    observed = utc_time(at)
    if not observed or type(run_id) is not int or run_id <= 0:
        raise ValueError("Expected an offset-aware readback time and a positive run ID")
    if (
        not isinstance(summary, dict)
        or summary.get("competition_id") != COMPETITION
        or not isinstance(summary.get("bots"), list)
    ):
        raise ValueError("Expected an AI Arena competition 38 bot summary")
    if expected.keys() != BOT_IDS.keys() or any(
        not isinstance(md5, str) or not re.fullmatch(r"[0-9a-f]{32}", md5)
        for md5 in expected.values()
    ):
        raise ValueError("Expected checksums for all 16 ladder archives")

    rows = {}
    for bot in summary["bots"]:
        if not isinstance(bot, dict) or not isinstance(bot.get("name"), str):
            raise TypeError("Invalid bot record")
        name, bot_id = bot.get("name"), bot.get("id")
        if name not in BOT_IDS and bot_id not in BOT_IDS.values():
            continue
        if name in rows or type(bot_id) is not int or BOT_IDS.get(name) != bot_id:
            raise ValueError(f"Unexpected or duplicate bot identity {name} ({bot_id})")
        entry = bot.get("competition_participation")
        race = bot.get("plays_race")
        updated = bot.get("bot_zip_updated")
        uploaded = utc_time(updated)
        if (
            not isinstance(entry, dict)
            or not isinstance(race, dict)
            or entry.get("active") is not True
            or entry.get("competition") != COMPETITION
            or entry.get("bot") != bot_id
            or (race.get("id"), race.get("label")) != RACES[name[len("Mothman-")]]
            or bot.get("bot_zip_md5hash") != expected[name]
            or not uploaded
            or uploaded > observed
        ):
            raise ValueError(f"Live verification failed for {name}")

        counts = {key: entry.get(key) for key in COUNTS}
        raw_elo = entry.get("elo")
        if any(type(count) is not int or count < 0 for count in counts.values()):
            raise ValueError(f"Invalid game counts for {name}")
        matches, wins, losses, ties, crashes = counts.values()
        if (
            matches != wins + losses + ties
            or crashes > matches
            or type(raw_elo) is not int
            or raw_elo < 0
            or (matches and raw_elo == 0)
        ):
            raise ValueError(f"Invalid game counts or Elo for {name}")
        rows[name] = {
            "name": name,
            "id": bot_id,
            "engine": ENGINES[name],
            "cohort": COHORTS[name],
            "race": race["label"],
            "active": True,
            "updated": updated,
            "md5": expected[name],
            "elo": raw_elo if matches else None,
            **counts,
        }
        if matches == 0:
            rows[name]["seed_elo"] = raw_elo

    if rows.keys() != BOT_IDS.keys():
        missing = ", ".join(sorted(BOT_IDS.keys() - rows))
        raise ValueError(f"Missing bot records: {missing}")
    return {
        "competition_id": COMPETITION,
        "run_id": run_id,
        "at": observed.isoformat().replace("+00:00", "Z"),
        "bots": list(rows.values()),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--summary", type=Path, required=True)
    parser.add_argument("--archives", type=Path, required=True)
    parser.add_argument("--runtime", type=Path, required=True)
    parser.add_argument("--run-id", type=int, required=True)
    parser.add_argument("--at", required=True, help="Readback time with UTC offset")
    args = parser.parse_args()
    try:
        summary = json.loads(args.summary.read_bytes())
        expected = {
            name: digest(args.archives / f"{name}.zip", "md5") for name in BOT_IDS
        }
        report = verified_snapshot(summary, expected, args.run_id, args.at)
        path = args.runtime / "ratings" / f"{args.run_id}.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        write_json(path, report)
    except (OSError, TypeError, ValueError) as error:
        parser.error(str(error))
    print(path)


if __name__ == "__main__":
    main()
