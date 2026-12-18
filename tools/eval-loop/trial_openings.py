"""Check opponent openings before attributing a release trial score change."""

import argparse
import json
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from opening_pairs import ARMS, changes, opening
from play_review import BASE, parse
from trial_redirects import DECODE_ERRORS, ERRORS, sample, sha


def inspect(pair):
    row = pair.copy()
    games = {}
    for arm in ARMS:
        path = Path(pair[arm]["replay"])
        row[arm] = pair[arm].copy()
        try:
            game = parse(path)
            if sha(path) != row[arm]["sha"]:
                raise ValueError("replay changed during decode")
            row[arm]["opening"] = opening(game)
            games[arm] = game
        except Exception as exc:
            if (
                not isinstance(exc, DECODE_ERRORS)
                and type(exc).__module__ != "s2protocol.decoders"
            ):
                raise
            row[arm]["error"] = f"{type(exc).__name__}: {exc}"
    row["differences"] = changes(*(row[a].get("opening") for a in ARMS))
    if len(games) == len(ARMS):
        # Compare starts on equal observation time. A macro Hatchery also
        # counts, so this cannot establish that a second base was mining.
        end = row["through_loop"] = min(g["end"] for g in games.values())
        for arm, game in games.items():
            row[arm]["additional_halls"] = [
                [t, name, x, y]
                for t, side, name, x, y, *_ in game["buildings"]
                if side == 1 and name in BASE and 0 < t <= end
            ]
    return row


def summary(rows):
    changed = sum(bool(r["differences"]) for r in rows)
    unknown = sum(r["differences"] is None for r in rows)
    swings = [r for r in rows if r["delta"]]
    yield f"{len(rows)} pairs, {changed} different openings, {unknown} unknown, {len(swings)} score changes"
    for r in swings:
        bot, opp, _, seed = r["fixture"]
        diff = r["differences"]
        why = "unknown" if diff is None else ", ".join(diff) or "similar opening"
        yield f"{bot} vs {opp} seed {seed} ({r['delta']:+g}) {why}"
        for arm in ARMS:
            data = r[arm]
            info = data.get("opening")
            label = info["opening"] if info else "unknown"
            if "additional_halls" in data:
                starts = data["additional_halls"]
                when = (
                    f"at loop {starts[0][0]}"
                    if starts
                    else f"absent through loop {r['through_loop']}"
                )
                label += f", our first extra hall {when}"
            yield f"  {arm} {label}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arena", type=Path)
    parser.add_argument("--candidate")
    parser.add_argument("--baseline")
    parser.add_argument("--first", type=int)
    parser.add_argument("--jobs", type=int, default=1)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("need at least one worker")
    try:
        pins, excluded, pairs = sample(
            args.arena, args.candidate, args.baseline, args.first
        )
        if args.jobs == 1 or not pairs:
            rows = list(map(inspect, pairs))
        else:
            with ProcessPoolExecutor(max_workers=min(args.jobs, len(pairs))) as pool:
                rows = list(pool.map(inspect, pairs))
        result = {**pins, "release_excluded": excluded, "pairs": rows}
        args.out.write_text(json.dumps(result, allow_nan=False) + "\n")
        print(*summary(rows), sep="\n")
    except ERRORS as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
