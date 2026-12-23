"""Check a completed local match against its saved replay and score both sides."""

import argparse
import json
from pathlib import Path

from native_opening import sha256
from replay_losses import parse_losses, report

RESULTS = {"Victory": [1, 2], "Defeat": [2, 1], "Tie": [3, 3]}
RACES = {"T": "Terran", "P": "Protoss", "Z": "Zerg"}


def review(match):
    replay = Path(match["replay_path"])
    if sha256(replay) != match["replay_sha256"]:
        raise ValueError("replay hash differs from the recorded match")
    side = match["player_id"]
    outcome = match["result"]
    if type(side) is not int or side not in (1, 2) or outcome not in RESULTS:
        raise ValueError("expected a completed SC2 duel")
    game = parse_losses(replay)
    other = 3 - side
    race, opponent = (RACES[game["bases"][str(i)][0]] for i in (side, other))
    if (
        race != match["race"]
        or match["requested"] not in ("Random", race)
        or match["opponent"] not in ("Random", opponent)
        or match["end_tick"] != game["end"]
        or len(game["result"]) != 2
        or [game["result"][i - 1] for i in (side, other)] != RESULTS[outcome]
        or len(match["player_results"]) != 2
        or any(
            row["player_id"] not in (side, other)
            or RESULTS.get(row["outcome"], [None])[0]
            != game["result"][row["player_id"] - 1]
            for row in match["player_results"]
        )
        or {row["player_id"] for row in match["player_results"]} != {1, 2}
    ):
        raise ValueError("replay and native match disagree")
    return {
        "replay_sha256": match["replay_sha256"],
        "matchup": f"{race[0]}v{opponent[0]}",
        "map": game["map"],
        "patch": game["patch"],
        "end_tick": game["end"],
        "result": outcome,
        "losses": report(game, side),
        "inflicted": report(game, other),
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", type=Path, nargs="+")
    args = parser.parse_args()
    print(json.dumps([review(json.loads(p.read_text())) for p in args.reports]))
